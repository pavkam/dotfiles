-- Files preview: file head, directory listing, binary and empty files, and
-- superseded reads. Runs under Rex, Lua 5.1+ or LuaJIT without a terminal.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local preview_module = dofile(root .. "/plugins/files/preview.lua")
local checks = 0
local function check(ok, msg) checks = checks + 1 assert(ok, msg) end
local function text(view)
  local rows = {}
  for _, line in ipairs(view:draw(60, 30, false)) do rows[#rows + 1] = (line:gsub("\27%[[%d;]*m", ""):gsub("%s+$", "")) end
  return table.concat(rows, "\n")
end

local commands = {}
local fs = { command = function(loc, argv)
  commands[#commands + 1] = { loc = loc, argv = argv }
  return { "wrapped", loc.host or "local", argv[1] }
end, backend_command = function(loc, args)
  commands[#commands + 1] = { loc = loc, argv = args, backend = true }
  return { "backend", loc.host or "local", args[1] }
end }
local pending = {}
local page = { read_named = function(_, key, argv, opts, done)
  assert(key == "preview")
  pending[#pending + 1] = { argv = argv, opts = opts, done = done }
end }
local preview = preview_module.new(ui, fs, { icons = false })

-- A text file shows its facts, then numbered lines from the head of the file.
local file = { name = "notes.txt", kind = "file", size = 2048, mtime = 1700000000, mode = "-rw-r--r--", path = "/w/notes.txt" }
check(preview:show(file, { host = "box", path = "/w/notes.txt" }, page, { "M", "warning" }))
check(commands[1].argv[1] == "head" and commands[1].argv[#commands[1].argv] == "/w/notes.txt" and commands[1].loc.host == "box",
  "Read the head of the file on its own host")
local shown = text(preview.view)
check(shown:find("notes.txt", 1, true) and shown:find("2 KiB", 1, true) and shown:find("-rw-r--r--", 1, true)
  and shown:find("M", 1, true), "Facts line: size, date, mode and Git state")
check(pending[1].done({ ok = true, stdout = "first\n\tsecond\n" }), "A finished read redraws")
shown = text(preview.view)
check(shown:find("   1  first", 1, true) and shown:find("   2    second", 1, true), "Numbered lines with tabs expanded")

-- A newer selection supersedes an older read.
local other = { name = "b.txt", kind = "file", size = 3, path = "/w/b.txt" }
preview:show(file, { path = "/w/notes.txt" }, page)
local stale = pending[#pending]
preview:show(other, { path = "/w/b.txt" }, page)
check(stale.done({ ok = true, stdout = "stale" }) == false, "A superseded read is ignored")
pending[#pending].done({ ok = true, stdout = "fresh" })
check(text(preview.view):find("fresh", 1, true) and not text(preview.view):find("stale", 1, true))

-- Binary and empty files.
preview:show(other, { path = "/w/b.txt" }, page)
pending[#pending].done({ ok = true, stdout = "PK\0\3" })
check(text(preview.view):find("Binary file", 1, true) and text(preview.view):find("Open in Leaf", 1, true))
local before = #pending
preview:show({ name = "empty", kind = "file", size = 0, path = "/w/empty" }, { path = "/w/empty" }, page)
check(#pending == before and text(preview.view):find("Empty file", 1, true), "Empty files need no read")

-- A directory lists its children with a count.
preview:show({ name = "src", kind = "directory", is_dir = true, path = "/w/src" }, { path = "/w/src" }, page)
check(commands[#commands].backend and commands[#commands].argv[1] == "peek", "List directories with the backend")
pending[#pending].done({ ok = true, stdout = "lib/\nmain.lua\nREADME.md\n" })
shown = text(preview.view)
check(shown:find("3 items", 1, true) and shown:find("1 folder", 1, true) and not shown:find("1 folders", 1, true) and shown:find("lib/", 1, true)
  and shown:find("main.lua", 1, true), "Directory count and listing")

-- Failures and searches.
preview:show(other, { path = "/w/b.txt" }, page)
pending[#pending].done({ ok = false, stderr = "Permission denied" })
check(text(preview.view):find("Permission denied", 1, true))
before = #pending
preview:show(other, { path = "/w/b.txt" }, { source = true, read_named = page.read_named })
check(#pending == before and text(preview.view):find("unavailable while searching", 1, true))
preview:show({ name = "link", kind = "link", path = "/w/link" }, { path = "/w/link" }, page)
check(text(preview.view):find("Symbolic link", 1, true))
check(preview:show(nil) and text(preview.view) == "", "No selection clears the preview")
check(ui.file_size(1536) == "1.5 KiB" and ui.file_size(12) == "12 B")

-- A remote read feeds local bat through stdin. Color stays out of the text
-- buffer even when the input itself contains terminal controls.
local code = { name = "-a b.lua", kind = "file", size = 28, path = "/w/-a b.lua" }
local loc = { host = "box", path = code.path }
local color = preview_module.new(ui, fs, { icons = false, bat = "/bin/batcat" })
color:show(code, loc, page)
pending[#pending].done({ ok = true, stdout = "local x = 1\r\n\t\27[2J" })
local bat = pending[#pending]
check(bat.argv[1] == "/bin/batcat" and bat.argv[#bat.argv - 1] == "--file-name=-a b.lua" and bat.argv[#bat.argv] == "-")
check(bat.opts.stdin == "local x = 1\n  ?[2J", "Highlight only sanitized text")
bat.done({ ok = true, stdout = "\27[38;2;10;20;30mlocal\27[0m x = \27[38;5;12m1\27[0m\n  \27[2J" })
local view = color.view
local painted = table.concat(view:draw(80, 10, false))
check(painted:find("\27[38;2;10;20;30mlocal", 1, true) and painted:find("\27[38;5;12m1", 1, true))
check(not painted:find("\27[2J", 1, true) and view.value:find("?[2J", 1, true))
local copied
function view:on_copy(value) copied = value return true end
view:handle("click", 4, 7)
view:handle("drag", 4, 12)
check(view:handle("copy") and copied == "local", "Mouse selection copies plain text")
check(view:draw(80, 10, true)[4]:find("\27[" .. ui.theme.text_selection .. "mlocal", 1, true),
  "Selection overrides cached syntax colors")
view:handle("select_right")
check(view:handle("copy") and copied == "local ", "Keyboard selection crosses color boundaries")
view:set_content({ { { "same", "31" } } })
check(view:draw(40, 4, false)[1]:find("\27[31msame", 1, true))
view:set_content({ { { "same", "32" } } })
check(view:draw(40, 4, false)[1]:find("\27[32msame", 1, true), "Changed styles invalidate cached rows")

color:show(code, loc, page)
pending[#pending].done({ ok = true, stdout = "plain" })
pending[#pending].done({ ok = false, stderr = "bat failed" })
check(text(view):find("plain", 1, true), "Failed highlighting preserves the plain preview")
color:show(code, loc, page)
pending[#pending].done({ ok = true, stdout = "late" })
local late = pending[#pending]
color:show(other, loc, page)
pending[#pending].done({ ok = true, stdout = "\0" })
check(late.done({ ok = true, stdout = "late" }) == false and text(view):find("Binary file", 1, true))

-- Drive the actual layout, paint hook and asynchronous job poller.
local commander = dofile(root .. "/plugins/files/commander.lua")
local entries = { file, other, code }
for _, entry in ipairs(entries) do entry.is_dir = false end
fs.list = function() return entries end
fs.format = function(where) return where.path end
local app = commander.new(ui, fs, {}, { preferences = ui.preferences("files", false), start = { path = "/w" }, preview = color, icons = false })
local jobs = {}
app.host = { exec = { start = function(argv)
  local job = { argv = argv }
  function job:running() return not self.result and not self.killed end
  function job:kill() self.killed = true end
  function job:wait() return self.result end
  jobs[#jobs + 1] = job
  return job
end } }
local function paint(w)
  local frame = app:frame(w, 24)
  app:on_paint()
  return frame
end
local function plain(line) return (line:gsub("\27%[[%d;]*m", "")) end
local narrow = paint(46)
check(#jobs == 0 and plain(narrow[4]):match("2 KiB$"), "Narrow listing uses the right edge without reading")
local medium = paint(100)
local facts = "2 KiB  -rw-r--r--  " .. os.date("%Y-%m-%d %H:%M", file.mtime)
check(plain(medium[4]):sub(-#facts) == facts, "Size, mode and date end at the list edge")
local off = paint(220)
check(#jobs == 0 and plain(off[4]):sub(-#facts) == facts, "Details starts off with a full-width listing")
for _, raw in ipairs({ "F1", "OP", "[P", "[11~", "[57364u" }) do
  check(app:binding(raw) == "toggle_details", "F1 binding " .. raw)
end
app:handle(app:binding("F1"))
local wide = app:frame(220, 24)
check(#jobs == 0, "Layout launches no commands")
check(plain(wide[4]):find(facts .. "│", 1, true), "Wide metadata ends at the divider")
app:on_paint()
check(#jobs == 1 and jobs[1].argv[3] == "head")
app:handle("down")
local moving = paint(160)
check(plain(moving[3]):find("❯", 1, true) and plain(moving[3]):find("3 B│", 1, true))
check(jobs[1].killed and #jobs == 1, "Moving immediately cancels an outstanding read")
app:handle("click", 4, 8)
local last = paint(160)
check(app.focus:current() == file and #jobs == 1, "Mouse movement also defers work")
app:animate(last, os.clock() + 1)
check(#jobs == 1, "The timer never starts a process")
paint(160)
check(#jobs == 2 and commands[#commands].loc.path == file.path)
jobs[2].result = { ok = true, stdout = "print(42)" }
app:poll_named()
check(#jobs == 3 and jobs[3].argv[1] == "/bin/batcat")
jobs[3].result = { ok = true, stdout = "\27[32mprint\27[0m(42)" }
app:poll_named()
check(text(view):find("print(42)", 1, true))
paint(160)
local wrapped = view.rows
paint(160)
check(wrapped == view.rows and #jobs == 3, "A stable split reuses wrapping and does not reread")
app:handle("up")
paint(160)
app:handle("down")
app:animate(paint(160), os.clock() + 1)
paint(160)
check(#jobs == 3 and view.rows == wrapped, "Returning to the displayed file reuses its preview")
app:handle("up")
paint(160)
app:animate(paint(46), os.clock() + 1)
paint(46)
check(#jobs == 3, "Collapsing the preview cancels its timer")
paint(160)
check(#jobs == 4, "Widening restores the requested preview")
app:handle(app:binding("F1"))
paint(160)
check(jobs[4].killed and app.body[2].mode == "hidden", "Hiding details cancels an active preview")
print("Files preview passed (" .. checks .. " checks)")
