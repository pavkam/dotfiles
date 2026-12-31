-- rex --timeout 3m do "$PWD/.config/rex/tests/files_native.lua" [ssh=host-alias]
-- Uses disposable Rex sessions and owned temporary directories on the chosen hosts.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local ui = dofile(root .. "/lib/ui.lua")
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
-- A viewer that opens a child owns that terminal. A separate CLI resize can
-- succeed without changing its size. Own only the disposable reader under test.
local function resize_reader(pane, width, height, title)
  assert(rex.session.attach{ session_id = pane.session })
  assert(rex.session.own_block{ session_id = pane.session, block_ids = { pane.id } })
  assert(rex.block.call("com.superlogical.terminal", "resize", {
    session_id = pane.session, block_id = pane.id, columns = width, rows = height }))
  wait_for(title .. " at " .. width .. " columns", function()
    local heading = screen(pane):match("\n(" .. title .. "[^\n]*)")
    return heading and ui.width(heading) == width
  end)
end
local function open_properties(pane, name, shortcut)
  key(pane, shortcut or "ctrl+g")
  local properties
  wait_for("properties pane for " .. name, function()
    local blocks = assert(rex.json.decode(run{ "rex", "block", "ls", "-s", pane.session, "--json" }))
    for _, block in ipairs(blocks.blocks) do
      if block.label == "📋 Properties · " .. name then
        properties = { session = pane.session, id = block.block_id }
        return true
      end
    end
  end)
  return properties
end
local function find_row(pane, text)
  visible(pane, text)
  local y = 0
  for line in (screen(pane) .. "\n"):gmatch("([^\n]*)\n") do
    y = y + 1
    if line:find(text, 1, true) then return y, line end
  end
  error("Missing row " .. text)
end
local function toggle_key(pane, shortcut, full, enabled)
  local label = ({ ["Show merged"] = "Merged", ["Merge commits"] = "Merges" })[full] or full
  visible(pane, shortcut .. " " .. label)
  -- Rex captures the ANSI foreground as its palette index, even in truecolor.
  local ink = enabled and "2" or "3"
  wait_for(shortcut .. " " .. label .. (enabled and " on" or " off"), function()
    local vt = command(pane, "capture", "--format=vt", "--trim")
    return vt:find("\27[38;5;" .. ink .. "m" .. shortcut .. "\27[0m " .. label, 1, true)
  end)
  if full == "Show merged" then
    key(pane, "ctrl+p")
    command(pane, "send", full)
    wait_for("Show merged key in Actions", function()
      local vt = command(pane, "capture", "--format=vt", "--trim")
      for line in vt:gmatch("[^\n]+") do
        if line:match("Show merged.-38;5;" .. ink .. "[;m].-" .. shortcut) then
          assert(not line:find("●", 1, true) and not line:find("○", 1, true))
          return true
        end
      end
    end)
    key(pane, "escape") -- Clear filter.
    key(pane, "escape") -- Close Actions.
    visible(pane, shortcut .. " " .. label)
  end
end
local function new_session(dir)
  local created = assert(rex.json.decode(run{ "rex", "new", "files-native-test", "--cwd", dir.path,
    "--json", "--", "sh", "-i" }))
  sessions[#sessions + 1] = created.session_id
  return { session = created.session_id, id = created.initial_windows[1].block_ids[1] }
end
local function action(source, name)
  local args = { "rex", "do", "-s", source.session, "-b", source.id, rex.args.launcher or name, "--json" }
  if rex.args.launcher then args[#args + 1] = "--action"; args[#args + 1] = name end
  return assert(rex.json.decode(run(args)))
end
local function new_files(source, name)
  local result = action(source, name or "open_files")
  assert(#result.block_ids == 1, "Each invocation opens exactly one Files block")
  local pane = { id = result.block_ids[1], session = source.session }
  visible(pane, "⌃P")
  return pane
end
-- Toggle tests use the real viewer with an isolated state directory. Other
-- panes still exercise the registered open_files action and its routing.
local function isolated_files(source, directory, state)
  local panes = dofile(root .. "/plugins/files/directory_panes.lua")
  local argv = panes.command(ui.command(root .. "/plugins/files/browser.lua", {
    source_block = source.id, work_block = source.id, manager = true,
    -- Match the native launcher's physical cwd (/tmp is a symlink on macOS).
    path = assert(fs.run(directory, { "realpath", directory.path })):gsub("\n$", ""),
  }))
  -- Give the test time to capture the progress card and cancel after staging,
  -- before a fast local rename commits. Only this disposable viewer uses it.
  local delay = state.path .. "/python3"
  local wrapper = assert(io.open(delay, "w"))
  wrapper:write([=[#!/bin/sh
if [ "$2/$3/$4" = "files/op/inspect" ] && [ -f "$XDG_STATE_HOME/cancel-test" ]; then sleep 1; fi
PATH=${PATH#*:}
exec python3 "$@"
]=])
  wrapper:close()
  run{ "chmod", "700", delay }
  local args = { "rex", "split", "-s", source.session, "-b", source.id, "--cwd", directory.path,
    "--label", "📁 Files", "--json", "--", "env", "XDG_STATE_HOME=" .. state.path,
    "PATH=" .. state.path .. ":" .. os.getenv("PATH") }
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
  -- Enter chooses nothing before the panes are listed.
  wait_for("the panes to choose from", function() return not screen(src):find("Loading…", 1, true) end)
  command(src, "send", query or dest.id:sub(-8))
  key(src, "enter")
end

-- The card to move files looks at them first. Until then a press on Move does nothing.
local function move_card(pane)
  visible(pane, "Move files")
  wait_for("the check of the files", function() return not screen(pane):find("Checking…", 1, true) end)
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
  run{ "rex", "api", "call", "-s", shell.session, "session.set_block_label", assert(rex.json.encode{
    block_id = shell.id, label = "Build" }) }
  local second = new_session(source)
  local state = temporary()
  local origin, duplicate = isolated_files(shell, source, state), new_files(shell, "open_git_log")
  visible(duplicate, "Directory tab fixture")
  key(duplicate, "shift+tab")
  visible(duplicate, "⌃G Info")
  assert(action(duplicate, "open_git_log").block_id == duplicate.id)
  visible(duplicate, "Directory tab fixture")
  key(duplicate, "shift+tab")
  visible(duplicate, "⌃G Info")
  command(origin, "do", "com.superlogical.terminal.resize", "columns=50", "rows=28")
  visible(origin, "⌃P Actions")
  visible(origin, "⌃C Copy")
  visible(origin, "⌃V Send")
  visible(origin, "⌃G Info")
  visible(origin, "⌃D Details")
  visible(origin, "F3 View")
  toggle_key(origin, "⌃H", "Hidden", false)
  visible(origin, "move-me")
  key(origin, "home")
  key(origin, "shift+down")
  visible(origin, "2 marked")
  local first_row, first_line = find_row(origin, "copy-me")
  assert(first_line:find("? ", 1, true) == 1, "Git status must start the row")
  command(origin, "send", ("\27[<4;12;%dM\27[<4;12;%dm"):format(first_row, first_row))
  visible(origin, "1 marked")
  key(origin, "escape")
  key(origin, "home")
  visible(origin, "copy-me · 14 B")
  key(origin, "ctrl+h")
  toggle_key(origin, "⌃H", "Hidden", true)
  visible(origin, ".git/")
  key(origin, "f1")
  visible(origin, "Actions · Files")
  key(origin, "escape")
  local reopened = isolated_files(shell, source, state)
  command(reopened, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  visible(reopened, "⌃D Details")
  toggle_key(reopened, "⌃H", "Hidden", true)
  visible(reopened, ".git/")
  assert(not screen(reopened):find("│", 1, true))
  key(reopened, "escape")
  key(origin, "ctrl+p")
  visible(origin, "Actions · Files")
  -- The divider moves while Actions looks up the pane that Send goes to. Wait
  -- for that name, so that nothing else changes the screen during the check.
  command(origin, "send", "Ctrl+V")
  wait_for("the pane of Send", function() return screen(origin):find("Send to [^\n]*Build") end)
  key(origin, "escape")
  key(origin, "home")
  visible(origin, "Open as root")
  local pointer = ("\27[<35;14;%dM"):format(find_row(origin, "Open as root"))
  key(origin, "up")
  visible(origin, "Open a local or SSH path")
  -- Compare passive motion against the settled keyboard selection, not an
  -- intermediate frame of the transition that opened the Actions menu.
  -- The divider moves by itself while something is read, so rows with a rule
  -- are left out.
  local function menu()
    return (command(origin, "capture", "--format=vt"):gsub("[^\n]*\226\148[\128\129][^\n]*", ""))
  end
  local before
  wait_for("Actions to settle", function()
    local current = menu()
    local stable = before == current
    before = current
    return stable
  end)
  command(origin, "send", pointer)
  rex.sleep(0.15)
  assert(menu() == before, "Passive motion changed Actions")
  key(origin, "down")
  visible(origin, "Use this folder as root")
  command(origin, "send", "Ctrl+H")
  visible(origin, "Toggle dotfiles")
  key(origin, "enter")
  toggle_key(origin, "⌃H", "Hidden", false)
  command(origin, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  visible(origin, "Git Log")
  visible(origin, "⌃C Copy")
  visible(origin, "⌃V Send")
  toggle_key(origin, "⌃H", "Hidden", false)
  visible(origin, "⌃R Refresh")
  assert(not screen(origin):find("Following", 1, true))
  local changed = temporary()
  assert(fs.run(changed, { "touch", changed.path .. "/work-changed" }))
  local function change_directory(dir)
    command(shell, "send", "cd " .. dir.path)
    key(shell, "enter")
  end
  navigate(origin, moved)
  change_directory(changed)
  visible(duplicate, "work-changed")
  local manual = screen(origin)
  assert(manual:find("Empty directory", 1, true) and not manual:find("Following", 1, true), manual)
  key(origin, "ctrl+p")
  command(origin, "send", "Resume following")
  visible(origin, "Resume following")
  key(origin, "enter")
  visible(origin, "work-changed")
  assert(not screen(origin):find("Following", 1, true))
  change_directory(source)
  visible(origin, "Git Log")
  visible(duplicate, "copy-me")
  local listing = screen(origin)
  for _, label in ipairs({ "Tab Views", "↑↓←→ Move", "Space Mark" }) do
    assert(not listing:find(label, 1, true), "Unexpected Files hint: " .. label)
  end
  key(origin, "home")
  local properties = open_properties(origin, "copy-me", "ctrl+d")
  visible(properties, "Timestamps")
  visible(properties, "Permissions")
  visible(properties, "14 bytes")
  assert(not screen(properties):find("Files  ", 1, true))
  assert(fs.run(source, { "chmod", "600", source.path .. "/copy-me" }))
  key(properties, "ctrl+r")
  visible(properties, "(0600)")
  for _, width in ipairs({ 36, 120 }) do
    resize_reader(properties, width, 30, "Timestamps")
    local text = screen(properties)
    assert(text:match("Timestamps.-\nPermissions") and text:find("-rw-------", 1, true))
    local mode = assert(text:match("\n([^\n]-)%(0600%)"))
    local owner = assert(text:match("\n([^\n]-)%(UID %d+%)"))
    local group = assert(text:match("\n([^\n]-)%(GID %d+%)"))
    assert(ui.width(mode) == ui.width(owner) and ui.width(mode) == ui.width(group))
  end
  key(properties, "escape")
  key(origin, "alt+o")
  visible(origin, "Directory tab fixture")
  visible(origin, "Merge fixture")
  visible(origin, "⌃D Details")
  assert(not screen(origin):find("Changed files", 1, true))
  key(origin, "f7")
  toggle_key(origin, "F7", "Merge commits", false)
  visible(origin, "Side branch fixture")
  wait_for("merge commit to leave the listing", function() return not screen(origin):find("Merge fixture", 1, true) end)
  key(origin, "/")
  visible(origin, "Back to filter")
  command(origin, "send", "fixture")
  visible(origin, "2 matches")
  key(origin, "f7")
  visible(origin, "Merge fixture")
  visible(origin, "3 matches")
  key(origin, "f7")
  visible(origin, "2 matches")
  key(origin, "escape")
  visible(origin, "Esc Close")
  for _, tab in ipairs({ "alt+t", "alt+b" }) do
    key(origin, tab)
    visible(origin, "integrated")
    if tab == "alt+t" then
      -- The Git Log names that branch too, and keys do nothing before the list is there.
      visible(origin, "2 worktrees")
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
    toggle_key(origin, "⌃M", "Show merged", true)
    key(origin, tab == "alt+b" and "ctrl+m" or "f7")
    toggle_key(origin, "⌃M", "Show merged", false)
    visible(origin, "main")
    wait_for("merged branch to leave the listing", function() return not screen(origin):find("integrated", 1, true) end)
  end
  key(origin, "alt+o")
  visible(origin, "Side branch fixture")
  visible(origin, "⌃D Details")
  toggle_key(origin, "F7", "Merge commits", false)
  local restored = isolated_files(shell, source, state)
  command(restored, "do", "com.superlogical.terminal.resize", "columns=120", "rows=28")
  toggle_key(restored, "⌃H", "Hidden", false)
  -- The files arrive before repository detection adds the Git tabs.
  visible(restored, "Git Log")
  for _, tab in ipairs({ "alt+o", "alt+t", "alt+b" }) do
    key(restored, tab)
    visible(restored, tab == "alt+b" and "↵ View log" or "⌃D Details")
    toggle_key(restored, tab == "alt+o" and "F7" or "⌃M", tab == "alt+o" and "Merge commits" or "Show merged", false)
  end
  key(restored, "escape")
  key(origin, "alt+f")
  visible(origin, "F3 View")
  command(origin, "do", "com.superlogical.terminal.resize", "columns=119", "rows=28")
  assert(not screen(origin):match("^[^\n]*%f[%a]Tree%f[%A]"), "Files is the only filesystem tab")
  assert(fs.run(source, { "mkdir", source.path .. "/folder" }))
  key(origin, "ctrl+r")
  visible(origin, "folder/")
  key(origin, "home")
  local folder = open_properties(origin, "folder")
  visible(folder, "Files  0")
  assert(fs.run(source, { "sh", "-ec", [[
    cd "$1"
    : > nested
    mkdir -p .hidden/deep
    ln -s .. .hidden/loop
    i=0
    while [ "$i" -lt 2048 ]; do : > ".hidden/deep/$i"; i=$((i+1)); done
  ]], "test", source.path .. "/folder" }))
  key(folder, "ctrl+r")
  visible(folder, "Files  2049")
  resize_reader(folder, 36, 30, "Timestamps")
  visible(folder, "Files  2049")
  visible(folder, "Permissions")
  key(folder, "escape")
  assert(fs.run(source, { "rm", "-rf", source.path .. "/folder/.hidden" }))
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
  choose(origin, duplicate, "f5", "Copy to Files pane")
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
  visible(origin, "Recent")
  key(origin, "tab")
  visible(origin, "Navigate")
  command(origin, "send", "F5")
  visible(origin, "Copy")
  key(origin, "escape")
  key(origin, "escape")

  command(origin, "do", "com.superlogical.terminal.resize", "columns=40", "rows=52")
  choose(origin, remote_sink, "f5", "Copy to Files pane", "QA transfer inbox")
  visible(origin, "Copy files")
  visible(origin, "copy-me")
  -- The buttons are the last rows of the card that are drawn.
  visible(origin, "[ Cancel ]")
  local sheet = screen(origin)
  assert(sheet:match("╭─ Copy files[^\n]*1 item ╮") and not sheet:find("├─", 1, true), "Inline title and count")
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
  move_card(origin)
  key(origin, "alt+m")
  visible(origin, "1 of 1 completed")
  wait_for("move card to close", function() return not screen(origin):find("[ Close ]", 1, true) end)
  visible(local_sink, "move-me")
  wait_for("source retirement", function() return fs.run(source, { "test", "!", "-e", source.path .. "/move-me" }) end)
  assert(fs.run(moved, { "cat", moved.path .. "/move-me" }) == "moved exactly")

  -- A recipient closed after selection must not silently turn into another
  -- pane or an operation against the last known path.
  choose(remote_sink, local_sink, "f6", "Move to Files pane")
  move_card(remote_sink)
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
  assert(io.open(state.path .. "/cancel-test", "w")):close()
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
  visible(origin, "Cancelled · 0 of 1 copied")
  wait_for("cancel cleanup", function() return not screen(origin):find("[ Close ]", 1, true) end)
  assert(fs.run(fresh, { "ls", "-A", fresh.path .. "/completed" }) == "", "No staged or final file after Cancel")
  assert(blocks() == before)
  key(origin, "f6")
  visible(origin, "Move to Files pane")
  key(origin, "alt+n")
  move_card(origin)
  command(origin, "send", fs.format(fresh) .. "/compl")
  key(origin, "tab")
  visible(origin, "/completed/")
  key(origin, "enter")
  visible(origin, "Moving")
  visible(origin, "■ Cancel")
  key(origin, "escape")
  visible(origin, "Cancelled · 0 of 1 moved")
  assert(os.remove(state.path .. "/cancel-test"))
  wait_for("move cancellation", function() return not screen(origin):find("[ Close ]", 1, true) end)
  assert(fs.run(fresh, { "ls", "-A", fresh.path .. "/completed" }) == "", "Cancelled Move leaves no staging files")
  assert(fs.run(source, { "cat", source.path .. "/copy-me" }) == "copied exactly")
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

  -- Select files in a dedicated commit reader, leaving the Git Log intact.
  git("add", "--", "copy-me")
  git("commit", "-qm", "First revision")
  assert(fs.run(source, { "sh", "-ec", [[
    cd "$1"
    printf 'new revision\n' > copy-me
    for n in 01 02 03 04 05 06 07 08 09 10 11 12 13 14 15 16 17 18 19 20; do
      printf 'only in file %s\n' "$n" > "part-$n.txt"
    done
  ]], "test", source.path }))
  git("add", "--", "copy-me", "part-*.txt")
  git("commit", "-qm", "Second revision")
  command(origin, "do", "com.superlogical.terminal.resize", "columns=150", "rows=28")
  key(origin, "alt+o")
  key(origin, "ctrl+r")
  visible(origin, "Second revision")
  key(origin, "home")
  assert(not screen(origin):find("part-01.txt", 1, true))
  key(origin, "ctrl+d")
  local commit
  wait_for("second revision commit pane", function()
    local all = rex.json.decode(run{ "rex", "block", "ls", "-s", shell.session, "--json" })
    for _, block in ipairs(all.blocks) do
      if block.label:find("🧩 Commit", 1, true) and block.label:find("Second revision", 1, true) then
        commit = { session = shell.session, id = block.block_id }
        return true
      end
    end
  end)
  resize_reader(commit, 36, 17, "Changed files")
  key(commit, "down")
  key(commit, "end")
  local row = find_row(commit, "part-19.txt")
  local click = ("\27[<0;10;%dM\27[<0;10;%dm"):format(row, row)
  command(commit, "send", click)
  wait_for("selected changed file", function() return screen(commit):match("❯ [^\n]*part%-19%.txt") end)
  key(commit, "enter")
  local patch
  wait_for("file diff pane", function()
    local all = rex.json.decode(run{ "rex", "block", "ls", "-s", shell.session, "--json" })
    for _, block in ipairs(all.blocks) do
      if block.label:find("± Diff", 1, true) and block.label:find("part-19.txt", 1, true) then
        patch = { session = shell.session, id = block.block_id }
        return true
      end
    end
  end)
  visible(patch, "+only in file 19")
  visible(patch, "⌃P Send")
  assert(not screen(patch):find("only in file 20", 1, true))
  assert(screen(commit):match("❯ [^\n]*part%-19%.txt"))
  key(patch, "escape")
  visible(commit, "part-19.txt")
end

local ok, err = xpcall(cases, debug.traceback)
for _, id in ipairs(sessions) do run{ "rex", "api", "call", "-s", id, "session.destroy" } end
for _, dir in ipairs(directories) do assert(fs.run(dir, { "rm", "-rf", dir.path })) end
assert(ok, err)
return "Independent native Files panes, cross-session destination selection, copy/move, compare and close handling passed"
