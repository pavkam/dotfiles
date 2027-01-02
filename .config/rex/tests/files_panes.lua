-- lua .config/rex/tests/files_panes.lua
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local ui = dofile(root .. "/lib/ui.lua")
local fs = dofile(root .. "/plugins/files/location.lua")
local panes = dofile(root .. "/plugins/files/file_panes.lua")
local ssh = { host = "test-host", path = "/my files/report.txt" }
local local_file = { path = ssh.path }
local has_leaf = true
local host = { args = { source_block = "source" }, block_id = "manager" }
local real_here = ui.here
ui.here = function() return { which = function(_, name) return name == "leaf" and has_leaf and "/usr/bin/leaf" or nil end } end
-- The remote read is the Files backend's cat over ssh.
function fs.backend_command(loc, args)
  assert(args[1] == "cat" and args[2] == loc.path)
  return { "ssh", "-T", "--", loc.host, "python3", "-c", "boot", "sha", "files", "cat", loc.path }
end
local last
local open = panes.opener(ui, fs, host, function(block, cwd, label, command, interactive)
  assert(block == host.block_id)
  last = { cwd = cwd, label = label, command = command, interactive = interactive }
  return { block_ids = { "child" } }
end, function(options) return { "rex", "do", "viewer", options } end)
local file = { kind = "file", is_dir = false }
assert(open("preview", local_file, file))
assert(last.label == "🔎 Preview · report.txt")
assert(last.command[1] == "leaf" and last.command[3] == local_file.path and last.cwd == "/my files")
assert(open("preview", ssh, file))
assert(last.label == "📸 Snapshot · report.txt · test-host")
assert(not last.cwd and last.command[1] == "sh" and last.command[5] == "report.txt" and last.command[6] == "ssh")
assert(open("edit", ssh, file))
assert(last.interactive and last.command[1] == "ssh" and last.command[2] == "-tt")
assert(open("info", ssh, file) and last.command[4].address == fs.format(ssh) and last.command[4].ssh_host == ssh.host)
local non_utf8 = { host = ssh.host, path = "/file" .. string.char(255) }
assert(open("info", non_utf8, file) and fs.parse(last.command[4].address).path == non_utf8.path)
assert(open("edit", non_utf8, file) and last.command[1] == "sh")
for _, arg in ipairs(last.command) do assert(not arg:find(string.char(255), 1, true)) end
assert(not open("preview", ssh, { kind = "other" }))
has_leaf = false
assert(open("preview", ssh, file) and last.command[4].file_detail == "preview")
ui.here = real_here

local wire = table.concat({ "-rw-r----- 5698 1735689600 501 20 0", "", "0640", "writer", "team",
  "1751328000", "1751328002", "1735689500" }, "\0")
local bytes
function fs.backend_run(loc, args, options, exec)
  if args[1] == "hexdump" then return bytes end
  assert(loc == ssh and args[2] == ssh.path)
  assert((args[1] == "info" and args[3] == "--details") or (args[1] == "count" and #args == 2))
  local result, err = exec(args, options)
  if result and result.ok then return result.stdout end
  return nil, err or result.stderr
end
local ran, clock = {}, os.clock()
local original = ui.app
function ui.app(opts)
  local page = original(opts)
  function page:run(status) assert(status.app == "rex-file-detail") return self end
  page.host = { exec = function(argv)
    ran[#ran + 1] = argv[1]
    if argv[1] == "count" then return { ok = true, stdout = "3 complete\n" } end
    return wire and { ok = true, stdout = wire } or { ok = false, stderr = "File unavailable" }
  end }
  return page
end
-- What the run loop does: a frame, the hook after it, then the reads.
local function turn(page, width, height)
  local lines = page:frame(width or 80, height or 24)
  if page.on_paint then page:on_paint() end
  clock = clock + 0.1
  page:poll_work(clock)
  return lines
end
local app = panes.detail(ui, fs, { location = ssh, file_detail = "info" })
assert(#ran == 0 and app.focus.value == "Loading…")
assert(table.concat(app:frame(80, 24), "\n"):find("Loading…", 1, true))
assert(#ran == 0, "The first frame waits for nothing")
turn(app)
turn(app)
assert(not app.focus.value:find("Files  ", 1, true) and table.concat(ran, " ") == "info", "A file has nothing to count")
local function refresh()
  app:handle("refresh")
  turn(app)
  turn(app)
end
local function frame(width, height)
  local lines = turn(app, width, height)
  for i, line in ipairs(lines) do
    lines[i] = line:gsub("\27%[[%d;]*m", "")
    assert(ui.width(lines[i]) <= width)
  end
  return table.concat(lines, "\n")
end
local function permissions(text, octal, mode, widest)
  local function position(fragment)
    local y = 0
    for line in (text .. "\n"):gmatch("([^\n]*)\n") do
      y = y + 1
      local x = line:find(fragment, 1, true)
      if x then return y, ui.width(line:sub(1, x - 1)) + 1 end
    end
    error("Missing " .. fragment .. "\n" .. text)
  end
  local timestamps = position("Timestamps")
  local heading = position("Permissions")
  assert(timestamps < heading and position("Changed") < heading, text)
  local first, middle, last = position("Mode"), position("Owner"), position("Group")
  assert(heading < first and first < middle and middle < last, text)
  local y, col = position("(" .. octal .. ")")
  local owner_y, owner_col = position("(UID 501)")
  local group_y, group_col = position("(GID 20)")
  assert(y < owner_y and owner_y < group_y and col == owner_col and col == group_col, text)
  if widest then
    local _, start = position(mode)
    assert(y == first and owner_y == middle and group_y == last and last == first + 2, text)
    assert(col == start + ui.width(widest) + 2, text)
  end
end
for _, w in ipairs({ 8, 27, 32, 50, 51, 95, 96, 120 }) do
  frame(w, 9)
  local text = frame(w, 32)
  assert((app.size.name == "xs") == (w <= 50))
  if w >= 27 then permissions(text, "0640", "-rw-r-----", w >= 32 and "-rw-r-----") end
  if w >= 50 then
    assert(text:find("report.txt", 1, true) and text:find("5.6 KiB (5698 bytes)", 1, true))
    assert(text:find(os.date("%Y-%m-%d %H:%M:%S %Z", 1735689600), 1, true))
    assert(text:find("writer", 1, true) and text:find("team", 1, true))
    assert(not text:find("Tab ", 1, true) and not text:find(" Move", 1, true))
    assert(text:find("⌃P Actions • Esc Close • ⌃R Refresh", 1, true), text)
  end
end
local copied
function ui.copy_text(value) copied = value return true end
-- The run loop copies in the pass after the key.
local function copy()
  app:handle("copy")
  app:poll_work(os.clock())
end
copy()
assert(copied == fs.format(ssh))
app:handle("select_all")
copy()
assert(copied == app.focus:plain_text() and copied:find(fs.format(ssh), 1, true))
for name, epoch in pairs({ Modified = 1735689600, Created = 1735689500, Accessed = 1751328000, Changed = 1751328002 }) do
  assert(copied:find(name .. "  " .. os.date("%Y-%m-%d %H:%M:%S %Z", epoch), 1, true), copied)
end
assert(copied:find("Timestamps", 1, true) < copied:find("Permissions", 1, true))
assert(copied:find("Mode  -rw-r-----  (0640)\nOwner  writer  (UID 501)\nGroup  team  (GID 20)", 1, true))
assert(not copied:find("─", 1, true) and not copied:find("\27", 1, true))
app:handle("click", 1, 1)
app:handle("drag", 1, 7)
app:handle("release", 1, 7)
copy()
assert(copied == "report", tostring(copied))
app:handle("select_all")
copy()
assert(copied == app.focus:plain_text())
for _, owners in ipairs({ { "writer", "team" }, { "owner-界-operations", "ops" },
  { "ops", "remote-files-界-maintainers" } }) do
  local owner, group = owners[1], owners[2]
  local mode, widest = "drwxr-xr-x", "drwxr-xr-x"
  for _, value in ipairs(owners) do if ui.width(value) > ui.width(widest) then widest = value end end
  wire = table.concat({ mode .. " 96 1 501 20 1", "", "0755", owner, group, "2", "3", "4" }, "\0")
  refresh()
  for _, w in ipairs({ 120, 27, 36, 50, 96 }) do
    local text = frame(w, 40)
    assert(text:find("Directory", 1, true))
    permissions(text, "0755", mode, w >= 50 and widest)
    app:handle("select_all")
    copy()
    assert(copied:find("Mode  " .. mode .. "  (0755)\nOwner  " .. owner ..
      "  (UID 501)\nGroup  " .. group .. "  (GID 20)", 1, true))
  end
end
wire = table.concat({ "lrwxrwxrwx 6 1 404 405 0", "absent", "0777", "", "", "", "", "" }, "\0")
assert(app:binding("\18") == "refresh")
refresh()
assert(frame(50, 24):find("Symbolic link", 1, true))
assert(app.focus.value:find("Target  absent", 1, true) and app.focus.value:find("UID 404", 1, true))
assert(not app.focus.value:find("Created", 1, true))
wire = table.concat({ "lrwxrwxrwx 6 1 404 405 1", "folder", "0777", "", "", "", "", "" }, "\0")
ran = {}
refresh() -- A link to a directory must not start a walk.
assert(not app.focus.value:find("Files  ", 1, true) and table.concat(ran, " ") == "info", table.concat(ran, " "))
wire = nil
refresh()
assert(frame(50, 18):find("Not up to date", 1, true) and frame(50, 18):find("Symbolic link", 1, true))
do -- Without properties the pane says that it has none.
  local empty = panes.detail(ui, fs, { location = ssh, file_detail = "info" })
  turn(empty)
  assert(table.concat(empty:frame(50, 18), "\n"):find("Cannot read properties", 1, true))
end
wire = table.concat({ "drwxr-xr-x 96 1 0 0 1", "", "0755", "", "", "", "", "" }, "\0")
refresh()
assert(frame(50, 18):find("Directory · Entry size  96 bytes", 1, true))

-- Control both reads one by one, also after they were cancelled.
do
  local jobs = {}
  wire = table.concat({ "drwxr-xr-x 96 1 0 0 1", "", "0755", "", "", "", "", "" }, "\0")
  local controlled = { start = function(argv)
    local job = { name = argv[1] }
    function job:running() return not self.result and not self.killed end
    function job:kill() self.killed = true end
    function job:wait() return assert(self.result) end
    jobs[#jobs + 1] = job
    return job
  end }
  local function open_folder()
    jobs = {}
    app = panes.detail(ui, fs, { location = ssh, file_detail = "info" })
    app.host.exec = controlled
  end
  local function names(first)
    local out = {}
    for i = first or 1, #jobs do out[#out + 1] = jobs[i].name end
    return table.concat(out, " ")
  end
  local function latest(name)
    for i = #jobs, 1, -1 do if jobs[i].name == name then return jobs[i] end end
  end
  local function answer(name, stdout, problem)
    latest(name).result = { ok = stdout ~= nil, stdout = stdout or "", stderr = problem or "" }
    turn(app)
    turn(app)
  end
  local function shows(words) assert(app.focus.value:find(words, 1, true), words .. "\n" .. app.focus.value) end
  open_folder()
  assert(#jobs == 0)
  turn(app)
  assert(names() == "info")
  latest("info").result = { ok = true, stdout = wire }
  clock = clock + 0.1
  app:poll_work(clock)
  assert(names() == "info", "No walk before the properties are on screen")
  local text = table.concat(app:frame(36, 32), "\n"):gsub("\27%[[%d;]*m", "")
  assert(text:find("Files  Counting…", 1, true) and text:find("Permissions", 1, true) and names() == "info")
  turn(app)
  turn(app)
  assert(names() == "info count")
  answer("count", "0 complete\n")
  assert(frame(36, 32):find("Files  0 ", 1, true))
  -- Coming back from a dialog, or time, walks through nothing again.
  app:handle("palette")
  turn(app)
  app:handle("close")
  for _ = 1, 3 do clock = clock + 400 turn(app) end
  assert(names() == "info count", names())

  -- A selection stays as it is while a count ends below it.
  app:handle("refresh")
  turn(app)
  turn(app)
  shows("Counting… · 0 before")
  assert(names(3):find("info", 1, true) and names(3):find("count", 1, true) and #jobs == 4, names())
  answer("info", wire)
  app:handle("click", 1, 1)
  app:handle("drag", 1, 7)
  answer("count", "1031 complete\n")
  app:handle("release", 1, 7)
  turn(app)
  shows("Counting… · 0 before")
  copy()
  assert(copied == "report")
  app:handle("click", 1, 1)
  app:handle("release", 1, 1)
  assert(frame(120, 32):find("Files  1031", 1, true))
  app:handle("select_all")
  copy()
  assert(copied:find("Files  1031\n", 1, true))
  app:handle("click", 1, 1)
  app:handle("release", 1, 1)

  -- A refresh ends the walk that runs, and nothing takes its late answer.
  app:handle("refresh")
  turn(app)
  turn(app)
  local old = latest("count")
  app:handle("refresh")
  turn(app)
  turn(app)
  assert(old.killed and latest("count") ~= old and not latest("count").killed)
  old.result = { ok = true, stdout = "999 complete\n" }
  answer("info", wire)
  shows("Counting… · 1031 before")
  answer("count", nil, "Folder is unreadable")
  shows("Files  1031 · Not up to date · Folder is unreadable")
  local before = #jobs
  app:handle("palette")
  turn(app)
  app:handle("close")
  for _ = 1, 3 do clock = clock + 400 turn(app) end
  assert(#jobs == before, "A walk that failed starts again only when asked")

  -- The properties fail: what was known stays, with the reason.
  app:handle("refresh")
  turn(app)
  turn(app)
  answer("info", nil, "Host is away")
  answer("count", "7 incomplete\n")
  text = frame(120, 32)
  assert(text:find("Not up to date · Host is away", 1, true) and text:find("Incomplete · 7 found", 1, true), text)

  for _, case in ipairs({
    { "0 incomplete\n", "Files  Incomplete\n" },
    { "0 compl", "Files  Unavailable · Invalid file count" },
    { nil, "Files  Unavailable · Gone" },
  }) do
    open_folder()
    turn(app)
    answer("info", wire)
    answer("count", case[1], "Gone")
    shows(case[2])
  end

  -- Nothing moves under a drag, also when the properties change.
  open_folder()
  turn(app)
  answer("info", wire)
  answer("count", "5 complete\n")
  app:handle("refresh")
  turn(app)
  turn(app)
  app:handle("click", 1, 1)
  app:handle("drag", 1, 7)
  answer("info", "drwx------ 96 1 0 0 1\0\0" .. table.concat({ "0700", "", "", "", "", "" }, "\0"))
  shows("drwxr-xr-x")
  app:handle("release", 1, 7)
  turn(app)
  shows("drwx------")

  -- The folder is a file now, so its walk has no point.
  open_folder()
  turn(app)
  answer("info", wire)
  app:handle("refresh")
  turn(app)
  turn(app)
  old = latest("count")
  answer("info", "-rw-r--r-- 7 1 0 0 1\0\0" .. table.concat({ "0644", "", "", "", "", "" }, "\0"))
  assert(old.killed and not app.focus.value:find("Files  ", 1, true))
  assert(not app:observed("count"))

  -- A closed page ends both.
  open_folder()
  turn(app)
  answer("info", wire)
  old = latest("count")
  app:handle("quit")
  assert(app.closed)
  app:shutdown()
  assert(old.killed)
  assert(not ui.queries(app.host):get({ "files", "properties", ssh.host, ssh.path }), "Nothing stays in the cache")
end

bytes = "4100ff42"
app = panes.detail(ui, fs, { location = ssh, file_detail = "preview" })
turn(app)
turn(app)
assert(app.focus.value:find("41 00 ff 42", 1, true))
bytes = "fffe"
refresh()
assert(app.focus.value:find("ff fe", 1, true))
bytes = "68690a"
refresh()
assert(app.focus.value == "hi\n")
bytes = nil
refresh()
assert(app.focus.value == "hi\n" and frame(60, 10):find("Not up to date", 1, true))
bytes = ""
refresh()
assert(app.focus.value == "" and not frame(60, 10):find("Not up to date", 1, true))
app:shutdown()
assert(ui.queries(app.host):get({ "files", "preview", ssh.host, ssh.path }) == nil, "No content stays in the cache")
-- A viewer can be started in an existing shell. Clear its status even on
-- errors so the next Files toggle leaves that shell available as its source.
local write, flush, previous_host = io.write, io.flush, _G.rex
local output = {}
io.write = function(value) output[#output + 1] = value end
io.flush = function() end
_G.rex = { exec = function() return { ok = true, stdout = "saved\n" } end }
local exited = pcall(ui.full_screen, { id = "files-view", app = "rex-files" }, {}, function() error("test exit") end)
io.write, io.flush, _G.rex = write, flush, previous_host
assert(not exited and table.concat(output):find("\27]7501;state=clear:id=files-view\7", 1, true))
print("File pane dispatch, remote editor, reader layout, selection/copy and binary preview passed")
