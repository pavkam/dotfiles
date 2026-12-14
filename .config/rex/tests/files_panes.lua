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
assert(last.command[1] == "leaf" and last.command[3] == local_file.path and last.cwd == "/my files")
assert(open("preview", ssh, file))
assert(not last.cwd and last.command[1] == "sh" and last.command[5] == "report.txt" and last.command[6] == "ssh")
assert(open("edit", ssh, file))
assert(last.interactive and last.command[1] == "ssh" and last.command[2] == "-tt")
assert(open("info", ssh, file) and last.command[4].address == fs.format(ssh))
local non_utf8 = { host = ssh.host, path = "/file" .. string.char(255) }
assert(open("info", non_utf8, file) and fs.parse(last.command[4].address).path == non_utf8.path)
assert(open("edit", non_utf8, file) and last.command[1] == "sh")
for _, arg in ipairs(last.command) do assert(not arg:find(string.char(255), 1, true)) end
assert(not open("preview", ssh, { kind = "other" }))
has_leaf = false
assert(open("preview", ssh, file) and last.command[4].file_detail == "preview")
ui.here = real_here

local app_class = ui.app
function ui.app(opts)
  local app = app_class(opts)
  function app:run(status) assert(status.app == "rex-file-detail") return self end
  return app
end
function fs.info(loc) return "Path  " .. fs.format(loc) .. "\nType  file" end
local bytes
function fs.backend_run(_, args) assert(args[1] == "hexdump") return bytes end
local app = panes.detail(ui, fs, { location = ssh, file_detail = "info" })
local function frame(width, height)
  local lines = app:frame(width, height)
  for _, line in ipairs(lines) do
    assert(ui.width((line:gsub("\27%[[%d;]*m", ""))) <= width)
  end
end
frame(27, 9)
frame(120, 18)
local copied
function ui.copy_text(value) copied = value return true end
app:handle("copy")
assert(copied == fs.format(ssh))
app:handle("select_all")
app:handle("copy")
assert(copied == fs.info(ssh))
app:handle("click", 2, 1)
app:handle("drag", 2, 5)
app:handle("copy")
assert(copied == "Path", tostring(copied))

bytes = "4100ff42"
app = panes.detail(ui, fs, { location = ssh, file_detail = "preview" })
frame(32, 10)
assert(app.focus.value:find("41 00 ff 42", 1, true))
bytes = "fffe"
app:handle("refresh")
assert(app.focus.value:find("ff fe", 1, true))
bytes = "68690a"
app:handle("refresh")
assert(app.focus.value == "hi\n")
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
