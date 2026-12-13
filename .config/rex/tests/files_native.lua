-- rex --timeout 3m do "$PWD/.config/rex/tests/files_native.lua" [ssh=host-alias]
-- Uses disposable Rex sessions and owned temporary directories on the chosen hosts.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local fs = dofile(root .. "/plugins/files/location.lua")
local sessions, directories = {}, {}
local here = { path = "/" }

local function run(argv)
  local result, err = rex.exec(argv)
  assert(result and result.ok, table.concat(argv, " ") .. ": " .. (err or (result and result.stderr) or "failed"))
  return result.stdout
end
local function temporary(host)
  local path = assert(fs.run({ host = host, path = "/" }, { "mktemp", "-d", "/tmp/rex-native-files.XXXXXXXX" }))
  assert(path:match("^/tmp/rex%-native%-files%.%w+\n$"))
  local dir = { host = host, path = path:sub(1, -2) }
  directories[#directories + 1] = dir
  return dir
end
local function wait_for(description, check)
  local deadline = os.time() + 20
  repeat
    if check() then return end
    rex.sleep(0.1)
  until os.time() >= deadline
  error("Timed out waiting for " .. description)
end
local function command(pane, name, ...)
  local args = { "rex", name, "-s", pane.session, "-b", pane.id }
  for _, word in ipairs({...}) do args[#args + 1] = word end
  return run(args)
end
local function key(pane, name) command(pane, "send-key", name) end
local function screen(pane) return command(pane, "capture", "--trim") end
local function visible(pane, text)
  local ok, err = pcall(wait_for, text, function() return screen(pane):find(text, 1, true) end)
  if not ok then error(err .. "\n" .. screen(pane)) end
end
local function new_session(dir)
  local created = assert(rex.json.decode(run{ "rex", "new", "files-native-test", "--cwd", dir.path,
    "--json", "--", "sh", "-i" }))
  sessions[#sessions + 1] = created.session_id
  return { session = created.session_id, id = created.initial_windows[1].block_ids[1] }
end
local function new_files(source)
  local args = { "rex", "do", "-s", source.session, "-b", source.id, rex.args.launcher or "open_files", "--json" }
  if rex.args.launcher then args[#args + 1] = "--action"; args[#args + 1] = "open_files" end
  local result = assert(rex.json.decode(run(args)))
  assert(#result.block_ids == 1, "Each invocation opens exactly one Files block")
  local pane = { id = result.block_ids[1], session = source.session }
  visible(pane, pane.id:sub(-8))
  return pane
end
local function navigate(pane, dir)
  key(pane, "f2")
  visible(pane, "Open directory")
  command(pane, "send", assert(fs.format(dir)))
  key(pane, "enter")
  visible(pane, dir.path:match("/([^/]+)$"))
  visible(pane, "Empty directory")
end
local function choose(src, dest, shortcut, title, query)
  key(src, shortcut)
  visible(src, title)
  command(src, "send", query or dest.id:sub(-8))
  key(src, "enter")
end

local function cases()
  local source, destination, moved = temporary(), temporary(rex.args.ssh), temporary()
  assert(fs.run(source, { "git", "-C", source.path, "init", "-q" }))
  assert(fs.run(source, { "git", "-C", source.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
    "-c", "commit.gpgsign=false", "commit", "--allow-empty", "-qm", "Directory tab fixture" }))
  assert(fs.run(here, { "sh", "-ec", [[printf '%s' 'copied exactly' > "$1"; printf '%s' 'moved exactly' > "$2"]],
    "test", source.path .. "/copy-me", source.path .. "/move-me" }))
  local shell = new_session(source)
  local second = new_session(source)
  local origin, duplicate = new_files(shell), new_files(shell)
  visible(origin, "Git Log")
  assert(not screen(origin):match("^[^\n]*%f[%a]Tree%f[%A]"), "Files is the only filesystem tab")
  assert(fs.run(source, { "mkdir", source.path .. "/folder" }))
  assert(fs.run(source, { "touch", source.path .. "/folder/nested" }))
  key(origin, "f3")
  visible(origin, "folder/")
  key(origin, "home")
  key(origin, "enter")
  visible(origin, "nested")
  key(origin, "right")
  key(origin, "space")
  visible(origin, "1 marked")
  key(origin, "home")
  key(origin, "left")
  wait_for("folder to collapse", function() return not screen(origin):find("nested", 1, true) end)
  key(origin, "tab")
  visible(origin, "Directory tab fixture")
  key(origin, "shift+tab")
  visible(origin, "1 marked")
  key(origin, "f5")
  visible(origin, "Copy to Files pane")
  command(origin, "send", duplicate.id:sub(-8))
  key(origin, "enter")
  visible(origin, "Copy 1 item")
  key(origin, "alt+o")
  visible(origin, "1 of 1 completed")
  assert(fs.run(source, { "test", "-f", source.path .. "/nested" }))
  assert(fs.run(source, { "rm", source.path .. "/nested", source.path .. "/folder/nested" }))
  assert(fs.run(source, { "rmdir", source.path .. "/folder" }))
  key(origin, "f3")
  key(origin, "home")
  local local_sink, remote_sink = new_files(duplicate), new_files(second)
  local spare = new_files(local_sink)
  assert(spare.id ~= origin.id and duplicate.id ~= spare.id)
  run{ "rex", "api", "call", "-s", second.session, "session.set_block_label", assert(rex.json.encode{
    block_id = remote_sink.id, label = "QA transfer inbox" }) }
  navigate(local_sink, moved)
  navigate(remote_sink, destination)
  choose(origin, spare, "alt+w", "Focus Files pane")
  wait_for("selected native pane to gain focus", function()
    local state = assert(rex.json.decode(run{ "rex", "session", "inspect", shell.session, "--json" }))
    return state.windows[1].focused_block_id == spare.id
  end)

  -- An existing pane's keyboard shortcut opens another pane at its browsed
  -- location rather than at its original terminal cwd.
  local clone = new_files(remote_sink)
  visible(clone, destination.path:match("/([^/]+)$"))
  visible(clone, "Empty directory")
  run{ "rex", "block", "close", "-s", clone.session, clone.id }

  -- Pickers must use native identity even when pane names/directories match.
  choose(origin, duplicate, "f5", "Copy to Files pane")
  visible(origin, "same directory")
  key(origin, "f10")
  visible(origin, "Commander actions")
  assert(screen(origin):find("Copy", 1, true))
  key(origin, "escape")

  command(origin, "do", "com.superlogical.terminal.resize", "columns=40", "rows=52")
  choose(origin, remote_sink, "f5", "Copy to Files pane", "QA transfer inbox")
  visible(origin, "Copy 1 item")
  visible(origin, "copy-me")
  local sheet = screen(origin)
  local buttons = assert(sheet:find("[ Cancel ]", 1, true), "Missing named transfer buttons")
  local _, rows_before_buttons = sheet:sub(1, buttons):gsub("\n", "")
  assert(rows_before_buttons < 14, "Single-file transfer buttons should be next to the manifest")
  key(origin, "escape")
  assert(fs.run(destination, { "test", "!", "-e", destination.path .. "/copy-me" }))
  choose(origin, remote_sink, "f5", "Copy to Files pane")
  visible(origin, "Copy 1 item")
  key(origin, "alt+o")
  visible(origin, "1 of 1 completed")
  visible(remote_sink, "copy-me")
  assert(fs.run(destination, { "cat", destination.path .. "/copy-me" }) == "copied exactly")
  assert(fs.run(source, { "cat", source.path .. "/copy-me" }) == "copied exactly")

  choose(origin, remote_sink, "f11", "Compare with Files pane")
  visible(origin, "Differences marked")
  visible(remote_sink, "Differences marked")
  assert(screen(origin):find("1 marked", 1, true))
  choose(origin, local_sink, "f6", "Move to Files pane")
  visible(origin, "Move 1 item")
  key(origin, "alt+m")
  visible(local_sink, "move-me")
  wait_for("source retirement", function() return fs.run(source, { "test", "!", "-e", source.path .. "/move-me" }) end)
  assert(fs.run(moved, { "cat", moved.path .. "/move-me" }) == "moved exactly")

  -- A recipient closed after selection must not silently turn into another
  -- pane or an operation against the last known path.
  choose(remote_sink, local_sink, "f6", "Move to Files pane")
  visible(remote_sink, "Move 1 item")
  run{ "rex", "block", "close", "-s", local_sink.session, local_sink.id }
  key(remote_sink, "alt+m")
  wait_for("closed destination notice", function()
    local text = screen(remote_sink):lower()
    return text:find("available", 1, true) or text:find("closed", 1, true)
  end)
  assert(fs.run(destination, { "cat", destination.path .. "/copy-me" }) == "copied exactly")
  assert(fs.run(moved, { "test", "!", "-e", moved.path .. "/copy-me" }))
  visible(origin, "copy-me")
  visible(spare, "copy-me")

  -- Create a fresh transfer destination from within the chooser itself.
  local fresh = temporary()
  key(origin, "f5")
  visible(origin, "Copy to Files pane")
  key(origin, "alt+n")
  visible(origin, "Directory for the new Files pane")
  command(origin, "send", fs.format(fresh))
  key(origin, "enter")
  visible(origin, "Copy 1 item")
  key(origin, "alt+o")
  visible(origin, "1 of 1 completed")
  assert(fs.run(fresh, { "cat", fresh.path .. "/copy-me" }) == "copied exactly")
end

local ok, err = xpcall(cases, debug.traceback)
for _, id in ipairs(sessions) do run{ "rex", "api", "call", "-s", id, "session.destroy" } end
for _, dir in ipairs(directories) do assert(fs.run(dir, { "rm", "-rf", dir.path })) end
assert(ok, err)
return "Independent native Files panes, cross-session destination selection, copy/move, compare and close handling passed"
