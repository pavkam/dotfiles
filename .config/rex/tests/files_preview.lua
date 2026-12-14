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
local page = { read_async = function(_, argv, _, done) pending[#pending + 1] = { argv = argv, done = done } end }
local preview = preview_module.new(ui, fs, { icons = false })

-- A text file shows its facts, then numbered lines from the head of the file.
local file = { name = "notes.txt", kind = "file", size = 2048, mtime = 1700000000, mode = "-rw-r--r--", path = "/w/notes.txt" }
check(preview:show(file, { host = "box", path = "/w/notes.txt" }, page, { "M", "warning" }))
check(commands[1].argv[1] == "head" and commands[1].argv[#commands[1].argv] == "/w/notes.txt" and commands[1].loc.host == "box",
  "Read the head of the file on its own host")
local shown = text(preview.view)
check(shown:find("notes.txt", 1, true) and shown:find("2.0 KiB", 1, true) and shown:find("-rw-r--r--", 1, true)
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
preview:show(other, { path = "/w/b.txt" }, { source = true, read_async = page.read_async })
check(#pending == before and text(preview.view):find("unavailable while searching", 1, true))
preview:show({ name = "link", kind = "link", path = "/w/link" }, { path = "/w/link" }, page)
check(text(preview.view):find("Symbolic link", 1, true))
check(preview:show(nil) and text(preview.view) == "", "No selection clears the preview")
check(preview_module.size_label(1536) == "1.5 KiB" and preview_module.size_label(12) == "12 B")
print("Files preview passed (" .. checks .. " checks)")
