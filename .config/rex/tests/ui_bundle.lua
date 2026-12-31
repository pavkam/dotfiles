-- Remote bundles: run with rex do. A viewer bundled by ui.command(..., true)
-- finds every file of its plugin through ui.plugin_dir() on a host without them.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function check(ok, message) checks = checks + 1 assert(ok, message) end

local made = assert(rex.exec({ "mktemp", "-d" }))
local temp = made.stdout:match("^(%S+)")
local plugin = temp .. "/plugin/"
assert(rex.exec({ "mkdir", "-p", plugin, temp .. "/home" }))
local function put(path, text) local f = assert(io.open(path, "w")) f:write(text) f:close() end
put(plugin .. "init.lua", "error('init.lua runs on the client only')")
put(plugin .. "helper.lua", "return { answer = 42 }")
put(plugin .. "tool.py", "print('hi')")
put(plugin .. "notes.txt", "not part of the bundle")
put(plugin .. "viewer.lua", [[
local dir = ui.plugin_dir()
local helper = dofile(dir .. "helper.lua")
assert(ui.form_field and ui.path_completion)
assert(ui.effects and ui.transitions and ui.viewer_panes and ui.copy_value)
assert(io.open(require("dot.backend").dir() .. "/rexbackend/_completion.py")):close()
local f = assert(io.open(rex.args.out, "w"))
f:write(dir, "\n", tostring(helper.answer), "\n", tostring(io.open(dir .. "tool.py") ~= nil), "\n",
  tostring(io.open(dir .. "init.lua") ~= nil), "\n", tostring(io.open(dir .. "notes.txt") ~= nil), "\n",
  tostring(ui.remote), "\n")
f:close()
]])

local out = temp .. "/out.txt"
local command = ui.command(plugin .. "viewer.lua", { out = out }, true)
check(command[1] == "rex" and command[3] == "-e", "A remote command bootstraps through rex do -e")
-- Run it as the remote host would, with a HOME that has no ~/.config/rex.
local result = rex.exec(command, { env = { HOME = temp .. "/home", XDG_CACHE_HOME = "" }, timeout = 30 })
check(result and result.ok, "The bundle runs: " .. tostring(result and (result.stderr ~= "" and result.stderr or result.stdout)))
local f = assert(io.open(out))
local lines = {}
for line in f:lines() do lines[#lines + 1] = line end
f:close()
check(lines[1]:find(temp .. "/home/.cache/rex/plugins/", 1, true) == 1, "Files land in the host's cache: " .. lines[1])
check(lines[2] == "42", "Sibling Lua modules load from ui.plugin_dir()")
check(lines[3] == "true", "Python helpers travel too")
check(lines[4] == "false", "init.lua stays on the client")
check(lines[5] == "false", "Only Lua and Python files are bundled")
check(lines[6] == "true", "The bundled toolkit knows it runs remotely")

-- Locally the viewer's own directory is the plugin directory.
local local_command = ui.command(plugin .. "viewer.lua", { out = out })
check(local_command[3] == plugin .. "viewer.lua", "Local commands run the viewer in place")
check(rex.json.decode(local_command[5]).plugin_dir == plugin, "and pass its directory")

-- Exercise both sides of path completion without an SSH connection. Run the
-- remote shell word exactly as produced, in a disposable HOME.
local home = temp .. "/home"
assert(rex.exec({ "mkdir", "-p", home .. "/.ssh", home .. "/a folder" }).ok)
put(home .. "/.ssh/config", "Host sample\nHost *\n")
local remote, lookups = false, 0
local function run(argv, options)
  lookups = lookups + 1
  if argv[1] == "ssh" then
    check(argv[#argv - 1] == "dev@sample" and argv[#argv - 3] == "2222", "Remote lookup keeps user and port")
    remote = true
    argv = { "sh", "-c", argv[#argv] }
  end
  options.env = { HOME = home }
  return rex.exec(argv, options)
end
local complete = ui.path_completion{ base = { path = home }, directories = true, hosts = { "other" } }
local function first(value)
  local found, err = complete(value)
  local rows = found
  if found and found.key then
    rows = ui.queries(rex):get(found.key)
    if not rows then
      rows, err = found.fetch(run, { host = rex })
      ui.queries(rex):set(found.key, rows)
    end
    if rows and found.select then rows = found.select(rows) end
  end
  assert(rows and rows[1], err or value)
  return rows[1].value
end
check(first("ssh://dev@sa") == "ssh://dev@sample/", "Local SSH aliases respect the typed user")
check(first("ssh://ot") == "ssh://other/" and lookups == 1 and not remote, "Known hosts require no connection")
check(first("a f") == "a folder/", "Local paths preserve literal spaces")
check(first("ssh://dev@sample:2222/~/a") == "ssh://dev@sample:2222/~/a%20folder/" and remote,
  "The remote helper expands home and encodes URI segments")
complete = ui.path_completion{ base = { host = "dev@sample:2222", path = home } }
remote = false
check(first("a f") == "a folder/" and remote, "Relative paths use the active host")
remote = false
check(first("file://" .. home .. "/a") == "file://" .. home .. "/a%20folder/" and not remote,
  "Explicit file URIs always use the viewer host")

-- The follow-up must survive the coroutine that queued it.
local answers = {}
local screen = ui.app{ body = ui.label{ text = "test" }, on_refresh = function(self)
  answers[1] = assert(self:exec({ "printf", "one" })).stdout
  self:effect("follow", function(exec)
    answers[2] = assert(exec({ "printf", "two" })).stdout
    answers[3] = assert(exec({ "printf", "three" })).stdout
  end)
end }
screen:refresh()
check(screen.readers and not answers[1], "Refresh returns before a read completes")
local deadline = os.time() + 5
while screen.readers and os.time() < deadline do
  rex.sleep(0.01)
  screen:poll_named()
end
check(table.concat(answers) == "onetwothree" and not screen.readers, "Nested reads finish in order")

-- Independent viewer processes can update unrelated options in either order.
local a, b = ui.preferences("files", temp), ui.preferences("files", temp)
local control = ui.details_toggle(a, "log_details")
check(not control.checked, "Details starts off")
control:handle("open")
b:set("show_hidden", false)
ui.close_queries{ host = rex } -- a closing viewer writes what is left
local fresh = ui.preferences("files", temp)
check(ui.details_toggle(fresh, "log_details").checked, "Details survives reopening")
check(not fresh:get("show_hidden", true), "Off overrides an on default")
check(not ui.details_toggle(fresh, "branches_details").checked, "Tabs have independent preferences")
check(not ui.details_toggle(ui.preferences("notes", temp), "log_details").checked, "Plugins are isolated")
put(temp .. "/files/log_details", "invalid")
check(not ui.details_toggle(ui.preferences("files", temp), "log_details").checked, "Malformed state uses the default")
rex.exec({ "rm", "-rf", temp })
print("ui_bundle: " .. checks .. " checks passed")
