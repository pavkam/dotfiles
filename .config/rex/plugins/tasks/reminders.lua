-- Project deadlines live on the board authority, independently of open viewers.
local source = debug.getinfo(1, "S").source:sub(2)
local dir = source:match("^(.*)/[^/]+$") or "."
local mode = ...
local cli = mode == "--tick" or mode == "--clock" or mode == "--resume" or mode == "--supervise"
if cli then package.path = dir .. "/?.lua;" .. package.path end

local json = require("json")
local system = require("tasks_system")
local v = require("task_values")
local coordination = require("coordination")
local M = {}
local projects = { project = true }

-- March-based Gregorian calendar. OS local time, daylight saving and the host's
-- date(1) syntax must not affect an explicitly zoned deadline.
local function civil_days(y, m, d)
  if m <= 2 then y = y - 1 end
  local era = y // 400
  local year = y - era * 400
  local month = m + (m > 2 and -3 or 9)
  return era * 146097 + year * 365 + year // 4 - year // 100 + (153 * month + 2) // 5 + d - 1 - 719468
end

local function week_one(y)
  local jan4 = civil_days(y, 1, 4)
  return jan4 - (jan4 + 3) % 7
end

local function date_parts(text)
  local y, m, d, rest = text:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)(.*)$")
  if not y then y, m, d, rest = text:match("^(%d%d%d%d)(%d%d)(%d%d)(.*)$") end
  if y then
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if y < 1 or m < 1 or m > 12 or d < 1 then return end
    local days = civil_days(y, m, d)
    local next_month = m == 12 and civil_days(y + 1, 1, 1) or civil_days(y, m + 1, 1)
    if days < next_month then return days, rest end
    return
  end
  local week, day
  y, week, day, rest = text:match("^(%d%d%d%d)%-W(%d%d)%-(%d)(.*)$")
  if not y then y, week, day, rest = text:match("^(%d%d%d%d)W(%d%d)(%d)(.*)$") end
  if not y then
    y, week, rest = text:match("^(%d%d%d%d)%-?W(%d%d)(.*)$")
    day = "1"
  end
  if y then
    y, week, day = tonumber(y), tonumber(week), tonumber(day)
    local days = week_one(y) + 7 * (week - 1) + day - 1
    if y > 0 and week > 0 and day >= 1 and day <= 7 and days < week_one(y + 1) then return days, rest end
  end
end

local function time_parts(text)
  local whole, fraction = text:match("^(.-)[.,](%d+)$")
  text = whole or text
  local h, m, s
  if text:match("^%d%d$") then
    h = text
  elseif text:find(":", 1, true) then
    h, m, s = text:match("^(%d%d):(%d%d):(%d%d)$")
    if not h then h, m = text:match("^(%d%d):(%d%d)$") end
  else
    h, m, s = text:match("^(%d%d)(%d%d)(%d%d)$")
    if not h then h, m = text:match("^(%d%d)(%d%d)$") end
  end
  h, m, s = tonumber(h), tonumber(m) or 0, tonumber(s) or 0
  if not h or h > 23 or m > 59 or s > 59 then return end
  local micros = tonumber(((fraction or "") .. "000000"):sub(1, 6))
  return (h * 60 + m) * 60 + s, micros
end

local function timestamp(text)
  if type(text) ~= "string" then return end
  local days, rest = date_parts(text)
  if not days or rest == "" then return end
  rest = rest:sub(utf8.offset(rest, 2) or #rest + 1)
  local clock, sign, zone = rest:match("^(.-)([+-])(.+)$")
  if not clock then clock = rest:match("^(.-)Z$") end
  if not clock then return end
  local seconds, micros = time_parts(clock)
  if not seconds then return end
  local epoch = days * 86400 + seconds
  if zone then
    local offset, fraction = time_parts(zone)
    if not offset then return end
    local multiplier = sign == "+" and 1 or -1
    epoch, micros = epoch - multiplier * offset, micros - multiplier * fraction
  end
  -- Match integer Unix timestamps, including truncation toward zero before 1970.
  epoch = epoch + micros // 1000000
  if epoch < 0 and micros % 1000000 ~= 0 then epoch = epoch + 1 end
  return epoch
end

local function deadline(args)
  if (args.due ~= nil) == (args.delay ~= nil) then
    v.fail("Specify either an ISO 8601 due time with timezone or a delay in seconds")
  end
  if args.delay ~= nil then
    if math.type(args.delay) ~= "integer" or args.delay < 0 or args.delay > 315360000 then
      v.fail("delay must be between zero and ten years in seconds")
    end
    return os.time() + args.delay
  end
  return timestamp(args.due) or v.fail("due must be an ISO 8601 date and time including its timezone")
end

local function records(db)
  local state = db.state
  if not v.scalar(state.reminders) then state.reminders = json.array() end
  if not v.scalar(state.reminder_deliveries) then state.reminder_deliveries = json.array() end
  return state.reminders, state.reminder_deliveries
end

local function lookup(rows, field, value)
  for _, r in ipairs(rows) do
    if r[field] == value then return r end
  end
end

function M.run(t, op, args)
  local rows, deliveries = records(t.db)
  if op == "cancel_reminder" then
    local row = lookup(rows, "id", v.number(args.id, "id"))
    if not row then v.fail("Unknown reminder") end
    if row.status == "sent" then v.fail("Reminder already sent") end
    if (row.status or "scheduled") == "scheduled" then
      local project = t:item(row.project, projects)
      row.status = "cancelled"
      t:log(project, "reminder cancelled", { reminder = v.pair(row.id, nil) })
    end
    return { id = row.id, status = "cancelled" }
  end
  local project = t:item(args.project, projects)
  if op == "reminders" then
    local scoped = {}
    for _, row in ipairs(rows) do
      if row.project == project.id then scoped[#scoped + 1] = row end
    end
    local page = t:page(scoped, args)
    for i, r in ipairs(page.items) do
      local row = v.copy(r)
      row.pane_name, row.event = row.pane_name or "", v.nullable(row.event)
      row.status = row.status or "scheduled"
      row.recipients, row.queued = 0, 0
      for _, d in ipairs(deliveries) do
        if d.event == row.event then
          row.recipients = row.recipients + 1
          if d.status == "queued" then row.queued = row.queued + 1 end
        end
      end
      page.items[i] = row
    end
    return page
  end
  if op ~= "remind" then v.fail("Unknown reminder operation") end
  local due = deadline(args)
  local message = args.description
  if type(message) ~= "string" or (utf8.len(message) or math.huge) > 4000 or v.trim(message) == "" then
    v.fail("description must contain 1 to 4000 characters")
  end
  message = v.trim(message)
  local last = 0
  for _, row in ipairs(rows) do last = math.max(last, row.id) end
  local id = v.next_id(last)
  rows[#rows + 1] = { id = id, project = project.id, due = due, description = message, block_id = t.block,
    agent = t.agent, pane_name = t.pane_name or "", status = "scheduled", event = json.null }
  t:log(project, "reminder scheduled", { reminder = v.pair(nil, id), due = v.pair(nil, due), description = v.pair(nil, message) })
  return { id = id, due = due, status = "scheduled" }
end

local function publish(db, now)
  local rows, deliveries = records(db)
  local due = {}
  for _, row in ipairs(rows) do
    if (row.status or "scheduled") == "scheduled" and row.due <= now then due[#due + 1] = row end
  end
  table.sort(due, function(a, b) return a.due < b.due or a.due == b.due and a.id < b.id end)
  local engine = require("engine")
  for i = 1, math.min(32, #due) do
    local row = due[i]
    local project = db.items[row.project]
    if not project or project.deleted == 1 or project.deleted == true then
      row.status = "cancelled"
    else
      local t = engine.new(db, row.block_id or "", row.agent or "", row.pane_name or "")
      local description = row.description or ""
      local event = t:log(project, "delivery reminder", {
        reminder = v.pair(nil, row.id), description = v.pair(nil, description), due = v.pair(nil, row.due),
      })
      row.status, row.event = "sent", event
      local blocks = {}
      for _, e in ipairs(v.events(db)) do
        if e.project == project.id and type(e.block_id) == "string" and e.block_id ~= "" then blocks[e.block_id] = true end
      end
      local recipients = {}
      for block in pairs(blocks) do recipients[#recipients + 1] = block end
      table.sort(recipients)
      for _, block in ipairs(recipients) do
        deliveries[#deliveries + 1] = { event = event, block_id = block, status = "pending" }
        coordination.ensure_watcher(db, block)
      end
    end
  end
end

local function claim(db)
  local rows, deliveries = records(db)
  local first
  for _, d in ipairs(deliveries) do
    if (d.status or "pending") == "pending" and (not first or d.event < first.event
        or d.event == first.event and d.block_id < first.block_id) then first = d end
  end
  if not first then return end
  local row = assert(lookup(rows, "event", first.event), "Missing reminder for delivery")
  local project = db.items[row.project]
  local message = ("[Tasks reminder #%d · %s %s] Project #%d %s\n%s"):format(
    row.id, row.agent or "", row.block_id or "", row.project, project and project.title or "", row.description or "")
  -- Commit the inbox receipt before contacting the pane. A lost queue response
  -- cannot distinguish a closed connection from an already accepted message.
  first.status = "inbox"
  return { event = first.event, block_id = first.block_id, message = message }
end

local function next_wake(path)
  -- Poll only the atomically replaced schedule. A read-only request can arrive
  -- before the board exists, including from a directory with a broken link.
  local state_path = path .. "/.board.json"
  if system.is_link(path) or system.is_link(state_path) then error("Unsafe Tasks board path", 0) end
  local found = system.lstat(state_path)
  if found and found.type ~= "file" then error("Expected a Tasks state file", 0) end
  local raw = found and assert(system.read(state_path)) or "{}"
  local state = json.decode(raw)
  for _, d in ipairs(state.reminder_deliveries or {}) do
    if (d.status or "pending") == "pending" then return 0 end
  end
  local due
  for _, row in ipairs(state.reminders or {}) do
    if (row.status or "scheduled") == "scheduled" and (not due or row.due < due) then due = row.due end
  end
  if due then return math.min(300, math.max(0, due - os.time())) end
end

local function board_path(path)
  assert(type(path) == "string" and path:sub(1, 1) == "/", "Expected an absolute Tasks board path")
  return (path:gsub("/+$", ""))
end

function M.tick(boardpath, send)
  local path = board_path(boardpath)
  local transaction = require("files").transaction
  local delivery = transaction(path, true, function(db)
    publish(db, os.time())
    return claim(db)
  end)
  for attempt = 1, 4 do
    if not delivery then break end
    send = send or require("transport").notify
    local ok, queued = pcall(send, delivery.block_id, delivery.message)
    delivery = transaction(path, true, function(db)
      if ok and queued == true then
        for _, d in ipairs(db.state.reminder_deliveries) do
          if d.event == delivery.event and d.block_id == delivery.block_id then d.status = "queued"; break end
        end
      end
      if attempt < 4 then return claim(db) end
    end)
  end
  return next_wake(path)
end

-- .clock is both the legacy advisory lock inode and the wake signal. Replacing
-- the file would let a second authority acquire a different inode. The shell
-- elects a supervisor without waiting, then passes it the open lock descriptor.
-- Starts the board's reminder clock unless one already runs. The clock runs
-- under an exclusive flock(1)/lockf(1) lock on .clock, the lock older clients
-- also take, from a detached supervisor (--supervise) that resumes afterwards.
local function launch_clock(lua, script, board, changed, pending)
  local signal = board .. "/.clock"
  if system.is_link(board) or system.is_link(signal) then error("Unsafe Tasks clock path", 0) end
  local found = system.lstat(signal)
  if found and found.type ~= "file" then error("Expected a Tasks clock file", 0) end
  if not pending and not found then return end
  if changed then
    -- Wakes a running clock, which watches this file.
    system.os:with_umask("077", function()
      local file = assert(io.open(signal, "w"))
      file:write(("%d %d\n"):format(system.pid(), os.time()))
      file:close()
    end)
  end
  if not pending then return end
  assert(system.detach({ lua, script, "--supervise", board }, { umask = "077" }))
end

-- The clock under the lock, then a resume once the lock is released, since a
-- writer may have tried to start a clock while this one was retiring.
local function supervise(lua, script, board)
  local signal = board .. "/.clock"
  local locked = system.sysname() == "Darwin"
    and { "/usr/bin/lockf", "-k", "-s", "-t", "0", signal, lua, script, "--clock", board }
    or { "flock", "-o", "-xn", signal, lua, script, "--clock", board }
  local result = system.os:run(locked)
  local busy = system.sysname() == "Darwin" and 75 or 1
  if result.code == busy then return 0 end
  if not result.ok then return result.code end
  return system.os:run({ lua, script, "--resume", board }).code
end

local function interpreter()
  local name, i = "lua", -1
  while arg and arg[i] do name, i = arg[i], i - 1 end
  return name
end

local function script_dir()
  if dir:sub(1, 1) == "/" then return dir end
  return system.cwd() .. "/" .. dir
end

function M.ensure_clock(boardpath, schedule_changed)
  local path = board_path(boardpath)
  local pending = next_wake(path) ~= nil
  if not pending and not schedule_changed then return end
  local lua = system.which(interpreter()) or interpreter()
  launch_clock(lua, script_dir() .. "/reminders.lua", path, schedule_changed, pending)
end

local function clock(path)
  local root = script_dir()
  local options = json.encode({ lua = interpreter(), script = root .. "/reminders.lua", database = path, signal = path .. "/.clock" })
  while next_wake(path) ~= nil do
    local ok = system.run({ "rex", "do", root .. "/reminder_timer.lua", "--fail-fast", "--args", options })
    if not ok then
      -- A headless authority still publishes durable inbox notifications.
      local delay = M.tick(path)
      if delay == nil then return end
      system.sleep(math.max(1, math.min(delay, 5)))
    end
  end
end

if cli then
  local path = board_path(arg[2])
  if mode == "--tick" then
    io.write(json.encode({ delay = v.nullable(M.tick(path)) }), "\n")
  elseif mode == "--clock" then
    clock(path)
  elseif mode == "--supervise" then
    local lua = system.which(interpreter()) or interpreter()
    os.exit(supervise(lua, script_dir() .. "/reminders.lua", path))
  else
    M.ensure_clock(path, false)
  end
end
return M
