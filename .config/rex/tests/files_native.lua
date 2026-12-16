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
local function details_key(pane, enabled)
  visible(pane, "F1 Details")
  -- Rex captures the ANSI foreground as its palette index, even in truecolor.
  local ink = enabled and "2" or "3"
  wait_for("F1 Details " .. (enabled and "on" or "off"), function()
    local vt = command(pane, "capture", "--format=vt", "--trim")
    return vt:find("\27[38;5;" .. ink .. "mF1\27[0m Details", 1, true)
  end)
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
  visible(pane, "⌃P")
  return pane
end
-- Toggle tests use the real viewer with an isolated state directory. Other
-- panes still exercise the registered open_files action and its routing.
local function isolated_files(source, directory, state)
  local ui = dofile(root .. "/lib/ui.lua")
  local panes = dofile(root .. "/plugins/files/directory_panes.lua")
  local argv = panes.command(ui.command(root .. "/plugins/files/browser.lua", {
    source_block = source.id, work_block = source.id, manager = true,
    -- Match the native launcher's physical cwd (/tmp is a symlink on macOS).
    path = assert(fs.run(directory, { "realpath", directory.path })):gsub("\n$", ""),
  }))
  local args = { "rex", "split", "-s", source.session, "-b", source.id, "--cwd", directory.path,
    "--label", "📁 Files", "--json", "--", "env", "XDG_STATE_HOME=" .. state.path }
  for _, word in ipairs(argv) do args[#args + 1] = word end
  local result = assert(rex.json.decode(run(args)))
  local pane = { id = result.block_ids[1], session = source.session }
  visible(pane, "⌃P")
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
  local function git(...)
    assert(fs.run(source, { "git", "-C", source.path, "-c", "user.name=Test", "-c", "user.email=test@example.invalid",
      "-c", "commit.gpgsign=false", ... }))
  end
  git("init", "-q", "-b", "main")
  git("commit", "--allow-empty", "-qm", "Directory tab fixture")
  git("checkout", "-qb", "integrated")
  git("commit", "--allow-empty", "-qm", "Side branch fixture")
  git("checkout", "-q", "main")
  git("merge", "--no-ff", "-qm", "Merge fixture", "integrated")
  local linked = temporary()
  git("worktree", "add", "-q", linked.path, "integrated")
  assert(fs.run(here, { "sh", "-ec", [[printf '%s' 'copied exactly' > "$1"; printf '%s' 'moved exactly' > "$2"]],
    "test", source.path .. "/copy-me", source.path .. "/move-me" }))
  local shell = new_session(source)
  local second = new_session(source)
  local state = temporary()
  local origin, duplicate = isolated_files(shell, source, state), new_files(shell)
  command(origin, "do", "com.superlogical.terminal.resize", "columns=50", "rows=28")
  visible(origin, "⌃P Actions")
  visible(origin, "⌃C Copy")
  visible(origin, "⌃V Send")
  visible(origin, "⌃G Info")
  details_key(origin, false)
  visible(origin, "F3 View")
  visible(origin, "⌃H ○ Hidden")
  key(origin, "ctrl+h")
  visible(origin, "⌃H ● Hidden")
  visible(origin, ".git/")
  key(origin, "f1")
  details_key(origin, true)
  local reopened = isolated_files(shell, source, state)
  command(reopened, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  details_key(reopened, true)
  visible(reopened, "⌃H ● Hidden")
  visible(reopened, ".git/")
  visible(reopened, "│")
  key(reopened, "escape")
  key(origin, "ctrl+p")
  visible(origin, "Actions · Files")
  command(origin, "send", "Ctrl+H")
  visible(origin, "● Hidden")
  key(origin, "enter")
  visible(origin, "⌃H ○ Hidden")
  command(origin, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  visible(origin, "Git Log")
  visible(origin, "⌃C Copy path")
  visible(origin, "⌃V Send to work pane")
  visible(origin, "⌃H ○ Hidden")
  visible(origin, "⌃R Refresh")
  local listing = screen(origin)
  for _, label in ipairs({ "Tab Views", "↑↓←→ Move", "Space Mark" }) do
    assert(not listing:find(label, 1, true), "Unexpected Files hint: " .. label)
  end
  key(origin, "home")
  key(origin, "ctrl+g")
  local properties
  wait_for("file properties pane", function()
    local blocks = assert(rex.json.decode(run{ "rex", "block", "ls", "-s", shell.session, "--json" }))
    for _, block in ipairs(blocks.blocks) do
      if block.label == "📋 Properties · copy-me" then
        properties = { session = shell.session, id = block.block_id }
        return true
      end
    end
  end)
  visible(properties, "Timestamps")
  visible(properties, "Permissions")
  visible(properties, "14 bytes")
  assert(fs.run(source, { "chmod", "600", source.path .. "/copy-me" }))
  key(properties, "ctrl+r")
  visible(properties, "-rw-------  (0600)")
  key(properties, "escape")
  key(origin, "alt+o")
  visible(origin, "Directory tab fixture")
  visible(origin, "Merge fixture")
  details_key(origin, false)
  key(origin, "f1")
  visible(origin, "Changed files")
  key(origin, "f7")
  visible(origin, "F7 ○ Merge commits")
  visible(origin, "Side branch fixture")
  -- The previous commit can remain in the debounced detail pane for a frame.
  wait_for("merge commit to leave both panes", function() return not screen(origin):find("Merge fixture", 1, true) end)
  key(origin, "/")
  visible(origin, "Back to filter")
  command(origin, "send", "fixture")
  visible(origin, "1/2")
  key(origin, "f7")
  visible(origin, "Merge fixture")
  visible(origin, "1/3")
  key(origin, "f7")
  visible(origin, "1/2")
  key(origin, "escape")
  visible(origin, "Esc Close")
  for _, tab in ipairs({ "alt+t", "alt+b" }) do
    key(origin, tab)
    visible(origin, "integrated")
    if tab == "alt+t" then
      key(origin, "home")
      key(origin, "down")
      key(origin, "enter")
      local child
      local expected = "🌳 Worktree · " .. linked.path:match("[^/]+$") .. " · integrated"
      wait_for("worktree title " .. expected, function()
        local blocks = assert(rex.json.decode(run{ "rex", "block", "ls", "-s", shell.session, "--json" }))
        for _, block in ipairs(blocks.blocks) do
          if block.label == expected then
            child = { session = shell.session, id = block.block_id }
            return true
          end
        end
      end)
      command(child, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
      visible(child, "Branches")
      assert(not screen(child):find("Worktrees", 1, true))
      key(child, "alt+o")
      visible(child, "Side branch fixture")
      visible(child, "integrated")
      visible(child, linked.path:match("[^/]+$"))
      key(child, "escape")
    end
    visible(origin, "F7 ● Show merged")
    key(origin, "f7")
    visible(origin, "F7 ○ Show merged")
    visible(origin, "main")
    wait_for("merged branch to leave both panes", function() return not screen(origin):find("integrated", 1, true) end)
  end
  key(origin, "alt+o")
  visible(origin, "Side branch fixture")
  details_key(origin, true)
  visible(origin, "F7 ○ Merge commits")
  local restored = isolated_files(shell, source, state)
  command(restored, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  visible(restored, "⌃H ○ Hidden")
  for _, tab in ipairs({ "alt+o", "alt+t", "alt+b" }) do
    key(restored, tab)
    details_key(restored, tab == "alt+o")
    visible(restored, tab == "alt+o" and "F7 ○ Merge commits" or "F7 ○ Show merged")
  end
  key(restored, "escape")
  key(origin, "alt+f")
  visible(origin, "F3 View")
  -- Keep folder contents out of the side preview for the tree collapse check.
  command(origin, "do", "com.superlogical.terminal.resize", "columns=119", "rows=28")
  assert(not screen(origin):match("^[^\n]*%f[%a]Tree%f[%A]"), "Files is the only filesystem tab")
  assert(fs.run(source, { "mkdir", source.path .. "/folder" }))
  assert(fs.run(source, { "touch", source.path .. "/folder/nested" }))
  key(origin, "ctrl+r")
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
  visible(origin, "Copy files")
  assert(screen(origin):match("From[^\n]*│[^\n]*Destination"), "Wide review places the destination beside the source")
  key(origin, "alt+o")
  visible(origin, "1 of 1 completed")
  wait_for("copy card to close", function() return not screen(origin):find("[ Close ]", 1, true) end)
  assert(fs.run(source, { "test", "-f", source.path .. "/nested" }))
  assert(fs.run(source, { "rm", source.path .. "/nested", source.path .. "/folder/nested" }))
  assert(fs.run(source, { "rmdir", source.path .. "/folder" }))
  key(origin, "ctrl+r")
  key(origin, "home")
  local local_sink, remote_sink = new_files(duplicate), new_files(second)
  local spare = new_files(local_sink)
  assert(spare.id ~= origin.id and duplicate.id ~= spare.id)
  run{ "rex", "api", "call", "-s", second.session, "session.set_block_label", assert(rex.json.encode{
    block_id = remote_sink.id, label = "QA transfer inbox" }) }
  command(local_sink, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  visible(local_sink, "Git Log")
  navigate(local_sink, moved)
  local function check_single_view()
    local first = screen(local_sink):match("^[^\n]*")
    assert(first:find("Local", 1, true) and not first:find("Files", 1, true), first)
  end
  check_single_view()
  key(local_sink, "tab")
  check_single_view()
  key(local_sink, "f2")
  visible(local_sink, "Open directory")
  command(local_sink, "send", source.path)
  key(local_sink, "enter")
  visible(local_sink, "Git Log")
  key(local_sink, "tab")
  visible(local_sink, "Directory tab fixture")
  key(local_sink, "shift+tab")
  visible(local_sink, "copy-me")
  navigate(local_sink, moved)
  check_single_view()
  navigate(remote_sink, destination)
  choose(origin, spare, "alt+w", "Switch to Files pane")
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
  visible(origin, "Navigate")
  command(origin, "send", "F5")
  visible(origin, "Copy")
  key(origin, "escape")
  key(origin, "escape")

  command(origin, "do", "com.superlogical.terminal.resize", "columns=40", "rows=52")
  choose(origin, remote_sink, "f5", "Copy to Files pane", "QA transfer inbox")
  visible(origin, "Copy files")
  visible(origin, "copy-me")
  local sheet = screen(origin)
  assert(sheet:match("Copy files[^\n]*1 item[^\n]*\n├─"), "Title has a joined rule")
  assert(sheet:match("From[^\n]*\n.-copy%-me.-Destination"), "Narrow review stacks the source above the destination")
  local buttons = assert(sheet:find("[ Cancel ]", 1, true), "Missing named transfer buttons")
  local _, rows_before_buttons = sheet:sub(1, buttons):gsub("\n", "")
  assert(rows_before_buttons == 39, "Expected a centered 30-row card at 40×52, got buttons after " .. rows_before_buttons .. " rows")
  key(origin, "escape")
  assert(fs.run(destination, { "test", "!", "-e", destination.path .. "/copy-me" }))
  choose(origin, remote_sink, "f5", "Copy to Files pane")
  visible(origin, "Copy files")
  key(origin, "alt+o")
  visible(origin, "1 of 1 completed")
  wait_for("copy card to close", function() return not screen(origin):find("[ Close ]", 1, true) end)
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

  -- A typed path stays in the original dialog, without a new Files block.
  local function blocks() return #rex.json.decode(run{ "rex", "block", "ls", "-s", shell.session, "--json" }).blocks end
  local before = blocks()
  local fresh = temporary()
  key(origin, "f5")
  visible(origin, "Copy to Files pane")
  key(origin, "alt+n")
  visible(origin, "Destination")
  assert(fs.run(fresh, { "mkdir", fresh.path .. "/completed" }))
  command(origin, "send", fs.format(fresh) .. "/compl")
  key(origin, "tab")
  visible(origin, "/completed/")
  key(origin, "enter")
  visible(origin, "■ Cancel")
  visible(origin, "Copying")
  key(origin, "escape")
  visible(origin, "Cancelled")
  wait_for("cancel cleanup", function() return not screen(origin):find("[ Close ]", 1, true) end)
  assert(fs.run(fresh, { "ls", "-A", fresh.path .. "/completed" }) == "", "No staged or final file after Cancel")
  assert(blocks() == before)
  key(origin, "f5")
  visible(origin, "Copy to Files pane")
  key(origin, "alt+n")
  visible(origin, "Destination")
  command(origin, "send", fs.format(fresh) .. "/completed/")
  key(origin, "enter")
  visible(origin, "■ Cancel")
  visible(origin, "Copying")
  assert(blocks() == before)
  visible(origin, "1 of 1 completed")
  wait_for("copy card to close", function() return not screen(origin):find("[ Close ]", 1, true) end)
  assert(blocks() == before)
  assert(fs.run(fresh, { "cat", fresh.path .. "/completed/copy-me" }) == "copied exactly")
end

local ok, err = xpcall(cases, debug.traceback)
for _, id in ipairs(sessions) do run{ "rex", "api", "call", "-s", id, "session.destroy" } end
for _, dir in ipairs(directories) do assert(fs.run(dir, { "rm", "-rf", dir.path })) end
assert(ok, err)
return "Independent native Files panes, cross-session destination selection, copy/move, compare and close handling passed"
