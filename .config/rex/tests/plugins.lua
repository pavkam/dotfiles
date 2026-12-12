-- Exercise real plugin controllers with a fake Rex host and in-memory data.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function check(ok, msg)
  checks = checks + 1
  assert(ok, msg or "Plugin assertion failed")
end
local function has(screen, text) check(screen:find(text, 1, true), "Missing " .. text .. " in\n" .. screen) end

local function launch(name, host, filesystem, args)
  local file =
    assert(io.open(root .. "/plugins/" .. name .. (name == "files" and "/browser.lua" or "/viewer.lua")))
  local source = file:read("*a")
  file:close()
  local app
  local facade = setmetatable({}, { __index = ui })
  function facade.relaunch(options) return { "rex", "do", name, options } end
  function facade.file_view(opts)
    opts.list_dir = function(path, block)
      return host.block.call("com.superlogical.terminal", "list_dir", { path = path, block_id = block })
    end
    return ui.file_view(opts)
  end
  function facade.app(opts)
    opts.host = host
    app = ui.app(opts)
    function app:exec(...) return host.exec(...) end
    function app:run(status) self.status = status end
    return app
  end
  host.args = args or { source_block = "fixture", path = name == "notes" and "notes" or nil, store = "store" }
  host.session_id, host.block_id = "test", "viewer"
  local compile = loadstring or load
  assert(compile("local ui, rex, io = ...\n" .. source, "@" .. name))(facade, host, filesystem)
  local expected = host.args.commit_id and "rex-commit" or host.args.log_ref and "rex-git-log" or "rex-" .. name
  check(app.status.app == expected, name)
  if app.on_tick then app:on_tick(os.time()) end
  check(not app:binding("\17") and not app:binding("[113;5u"), "Ctrl+Q must not dismiss " .. name)
  return app
end

local function screen(app, w, h)
  w, h = w or 80, h or 18
  local lines = app:frame(w, h)
  for i = 1, h do
    lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "")
    assert(ui.width(lines[i]) <= w, lines[i])
  end
  return table.concat(lines, "\n")
end
local function key(app, action, y, x)
  app:handle(action, y, x)
  return screen(app)
end
local function searchable(app)
  local view = app:search_box()
  check(view and view.value == "")
  for ch in ("qjkGmushlxXyc?[]/"):gmatch(".") do
    check(not app:binding(ch), "Printable key consumed by plugin: " .. ch)
    key(app, "text", ch)
  end
  local lines, row, col = app:frame(80, 18)
  check(row == 1 and col > 54, "Search cursor belongs at the top right")
  has(lines[1]:gsub("\27%[[%d;]*m", ""), "  qjkGmushlxXyc?[]/")
  for _, w in ipairs({ 3, 12, 18, 37, 50 }) do
    screen(app, w, 6)
    screen(app, w, 12)
    check(app.search_x and app.search_x == w - ui.search_width(w) + 1)
  end
  check(app:binding("\1") == "select_all")
  local empty = screen(app, 32, 10)
  has(empty, "Esc Clear filter")
  check(not empty:find("↵", 1, true), "Empty search must not advertise row actions")
  key(app, "select_all")
  key(app, "insert", "aé界")
  key(app, "backspace")
  check(view.value == "aé")
  key(app, "refresh")
  check(app:search_box().value == "aé")
  key(app, "help")
  has(key(app, "text", "filter"), "Clear the filter")
  has(app:frame(80, 18)[1], "filter")
  key(app, "quit")
  check(app.help_top and app:search_box().value == "")
  has(key(app, "help"), "  aé")
  key(app, "quit")
  check(app:search_box().value == "" and not app.closed)
  key(app, "first")
end
local function common(app)
  check(app:binding("\3") == "copy" and app:binding("[99;5u") == "copy")
  check(app:binding("\22") == "paste_work" and app:binding("[118;5u") == "paste_work")
  for _, width in ipairs({ 1, 7, 18, 25, 33, 55, 80, 120 }) do
    screen(app, width, 2)
    screen(app, width, 8)
    screen(app, width, 18)
  end
  has(key(app, "help"), "Keyboard shortcuts")
  for _, width in ipairs({ 1, 8, 18, 23, 33, 50, 96, 120 }) do
    screen(app, width, 8)
  end
  app:handle("tab")
  check(app.help_top > 1)
  app:handle("backtab")
  check(app.help_top == 1)
  has(key(app, "text", "pane"), "Pane")
  has(key(app, "text", "xxxx"), "No matching shortcuts")
  has(key(app, "clear"), app.shortcuts[1].section)
  screen(app, 23, 6)
  key(app, "page_down")
  key(app, "help")
  check(not app.help_top and not app.closed)
end

local files = launch("files", {
  block = {
    call = function(_, method)
      assert(method == "list_dir")
      return { status = "ok", path = "/src", entries = { { name = "main.lua", file = true }, { name = "ui" } } }
    end,
  },
})
common(files)
searchable(files)
has(key(files, "text", "ml"), "main.lua")
check(files:selection_value() == "/src/main.lua")
has(key(files, "help"), "Navigation")
has(key(files, "text", "edit"), "Ctrl+E")
has(key(files, "quit"), "Keyboard shortcuts")
has(key(files, "quit"), "main.lua")
check(files.body:query() == "ml")
has(key(files, "clear"), "2/2")

do
  local commands, scoped, empty, long = {}, false, false, false
  local function fields(...) return table.concat({ ... }, "\0") end
  local splits, terminal_output = {}, {}
  local linked_sha = string.rep("def1", 10)
  local log_ref, empty_commit, fail_patch
  local patch_reads = 0
  local host = { block = {}, session = { new_split = function(opts)
    splits[#splits + 1] = opts
    return {}
  end } }
  function host.block.call(_, method, args)
    assert(method == "list_dir")
    local path = args.path ~= "" and args.path or "/repo"
    if path == "/old" then return { status = "not_found" } end
    return { status = "ok", path = path, entries = { { name = "main.lua", file = true } } }
  end
  function host.exec(argv)
    assert(argv[1] == "git" and argv[3] == "--no-optional-locks" and argv[4] == "-C")
    local cmd = argv[12]
    commands[#commands + 1] = cmd
    local stdout
    if cmd == "rev-parse" then
      if argv[5] == "/" then return { ok = false } end
      stdout = argv[5] .. "\ntrue\n"
    elseif cmd == "symbolic-ref" then stdout = "main\n"
    elseif cmd == "status" then stdout = " M main.lua\0?? folder/\0"
    elseif cmd == "log" then
      log_ref = argv[#argv - 1]
      scoped = log_ref == "refs/heads/feature/ui"
      stdout = fields("*   ", "abc12345", "def1 def2", "abc1234", "Ada", "today", "HEAD -> main", "Merge UI")
        .. "\n|\\  \n" .. fields("| * ", "def1", "", "def1", "Bea", "yesterday", "", "Add tabs") .. "\n"
      if long then
        local commits = {}
        for i = 1, 110 do
          commits[i] = fields("* ", tostring(i), "", tostring(i), "Ada", "today", "", "Commit " .. i)
        end
        stdout = table.concat(commits, "\n")
      end
    elseif cmd == "show" then
      local flags = table.concat(argv, " ")
      if flags:find("--patch", 1, true) then
        check(flags:find("--format= ", 1, true) and flags:find("--diff-merges=first-parent", 1, true))
        patch_reads = patch_reads + 1
        if fail_patch then return { ok = false, stderr = "Cannot read patch" } end
        stdout = empty_commit and "" or "diff --git a/main.lua b/main.lua\n@@ -1 +1 @@\n-old line\n+new line\n"
          .. string.rep(" context\n", 40)
      else
        local stats = empty_commit and "" or "\n\n3\t1\tmain.lua\n-\t-\timage.png\n 2 files changed, 3 insertions(+), 1 deletion(-)\n"
        stdout = fields("abc12345", "Ada", "today", "Merge UI\n\nKeep the views together.\n", stats)
      end
    elseif cmd == "worktree" then
      stdout = fields("worktree /repo", "HEAD abc12345", "branch refs/heads/main", "",
        "worktree /linked tree", "HEAD " .. linked_sha, "detached", "locked review", "",
        "worktree /old", "HEAD fed5", "branch refs/heads/feature/old", "prunable folder removed", "",
        "worktree /new", "HEAD " .. string.rep("0", 40), "branch refs/heads/new", "",
        "worktree /mirror", "HEAD abc12345", "detached", "", "")
    elseif cmd == "for-each-ref" then
      stdout = fields("refs/heads/feature/ui", "def1", " ", "", "", "Add tabs", "") .. "\n"
        .. fields("refs/heads/main", "abc1234", "*", "origin/main", "ahead 1", "Merge UI", "") .. "\n"
        .. fields("refs/remotes/origin/main", "def1", " ", "", "", "Add tabs", "") .. "\n"
        .. fields("refs/remotes/origin/HEAD", "def1", " ", "", "", "Add tabs", "refs/remotes/origin/main")
    else error("Unexpected command " .. tostring(cmd)) end
    return { ok = true, stdout = empty and cmd == "log" and "" or stdout }
  end
  local browser = launch("files", host)
  local function open_child(parent, action)
    parent.pulse_start = nil -- Compare the parent with its refresh animation at rest.
    local previous, n = screen(parent), #splits
    check(key(parent, action or "open") == previous, "Opening a child changed the parent view")
    check(#splits == n + 1)
    local split = splits[#splits]
    check(split.anchor_id == "viewer" and split.direction == "vertical" and split.side == "after" and split.focus)
    local opts = split.layout.block.options
    check(opts.command[1] == "rex" and opts.command[3] == "files")
    local args = opts.command[4]
    check(opts.cwd == args.path)
    local terminal_io = { write = function(text) terminal_output[#terminal_output + 1] = text end, flush = function() end }
    local child = launch("files", { session = host.session, block = host.block, exec = host.exec }, terminal_io, args)
    return child, args
  end
  has(screen(browser), "Git Log")
  has(browser:frame(80, 18)[1], "\27[30;106m  Files")
  has(browser:frame(80, 18)[2], string.rep("─", 80))
  has(screen(browser), " M ")
  check(#commands == 3, "Git pages should load on demand")
  has(key(browser, "tab"), "HEAD → main")
  searchable(browser)
  has(screen(browser), "│╲")
  local detail, commit_args = open_child(browser)
  check(detail:selection_value() == browser:selection_value() and detail:selection_value() == "abc12345")
  check(commit_args.path == "/repo" and commit_args.commit_id == "abc12345")
  local summary = screen(detail, 90, 24)
  has(summary, "Overview")
  has(summary, "Diff")
  has(summary, "Keep the views together.")
  check(summary:find("Message", 1, true) < summary:find("Merge UI", 1, true))
  check(summary:find("Keep the views together.", 1, true) < summary:find("Changed files", 1, true))
  check(summary:match("main%.lua +%+3  −1"))
  check(summary:match("image%.png +Binary"))
  local _, subjects = summary:gsub("Merge UI", "")
  check(subjects == 1 and patch_reads == 0)
  local copied
  local function verify_copy(expected)
    detail.focus.on_copy = function(_, text) copied = text return true end
    key(detail, detail:binding("\3"))
    check(copied == expected)
  end
  local message_row = 1
  for line in summary:gmatch("([^\n]*)\n") do
    if line:find("Merge UI", 1, true) then break end
    message_row = message_row + 1
  end
  key(detail, "click", message_row, 1)
  key(detail, "drag", message_row, 9)
  key(detail, "release", message_row, 9)
  verify_copy("Merge UI")
  key(detail, "left")
  key(detail, detail:binding("[1;6C"))
  verify_copy("Merge")
  key(detail, detail:binding("\127"))
  check(not detail.closed and detail.focus:selected_text() == "Merge")
  for _, w in ipairs({ 1, 12, 32 }) do screen(detail, w, 12) end
  screen(detail, 90, 24)
  local pane_count = #splits
  local tab_bar = detail.body[1]
  local patch = key(detail, "click", 1, tab_bar.hits[2][1])
  has(patch, "diff --git a/main.lua b/main.lua")
  has(patch, "+new line")
  check(not patch:find("Keep the views together.", 1, true) and not patch:find("Changed files", 1, true))
  key(detail, detail:binding("\1"))
  verify_copy("diff --git a/main.lua b/main.lua\n@@ -1 +1 @@\n-old line\n+new line\n" .. string.rep(" context\n", 40))
  key(detail, detail:binding("[127u"))
  check(not detail.closed and detail.focus:selected_text() == copied)
  key(detail, "document_start")
  key(detail, "page_down")
  local diff_top = detail.focus.top
  check(diff_top > 1)
  has(key(detail, "backtab"), "Changed files")
  check(detail.focus:selected_text() == "Merge")
  key(detail, "tab")
  check(detail.focus.top == diff_top and patch_reads == 1 and #splits == pane_count)
  has(key(detail, "open"), "Message")
  empty_commit = true
  has(key(detail, "refresh"), "No files changed")
  key(detail, "tab")
  has(key(detail, "refresh"), "No changes in this commit")
  empty_commit = false
  fail_patch = true
  local retry_detail = open_child(browser)
  has(key(retry_detail, "tab"), "Cannot read patch")
  key(retry_detail, "backtab")
  fail_patch = false
  has(key(retry_detail, "tab"), "+new line")
  for _, w in ipairs({ 1, 12, 32, 80, 140 }) do screen(detail, w, 8) end
  key(detail, "quit")
  check(detail.closed and not browser.closed)
  has(key(browser, "text", "Bea"), "Add tabs")
  check(not screen(browser):find("Merge UI", 1, true))
  local worktrees = key(browser, "tab")
  has(worktrees:match("^[^\n]*\n[^\n]*\n([^\n]*)"), " /repo   main   HEAD ✓")
  has(worktrees, " /mirror   Detached   HEAD")
  has(worktrees, " /linked tree   Detached   def1def1")
  has(worktrees, "⌃L Git Log")
  has(worktrees, "Locked · review")
  has(worktrees, "Prunable · folder removed")
  local narrow = screen(browser, 22, 18)
  has(narrow, " main")
  has(narrow, " HEAD")
  local _, mentions = worktrees:gsub("main", "")
  check(mentions == 1, "Worktrees should show main only on the current row")
  has(key(browser, "text", "linked"), "  linked")
  check(not screen(browser):find("main", 1, true))
  local ctrl_l = browser:binding("\12")
  check(ctrl_l and browser:binding("[108;5u") == ctrl_l)
  local log, child_args = open_child(browser, ctrl_l)
  check(child_args.path == "/repo" and child_args.log_ref == linked_sha and child_args.log_label == "def1def1")
  check(log_ref == linked_sha and log.status.id == "git-log-view")
  check(browser:selection_value() == "/linked tree" and log:selection_value() == "abc12345")
  has(screen(log), "Merge UI")
  local nested_detail = open_child(log)
  has(screen(nested_detail), "2 files changed")
  has(key(log, "text", "Bea"), "Add tabs")
  has(key(log, "refresh"), "  Bea")
  check(log_ref == linked_sha)
  has(screen(browser), "  linked")
  key(browser, "clear")
  local n = #splits
  key(browser, "text", "/old")
  has(key(browser, "open"), "Cannot open worktree")
  key(browser, "clear")
  has(key(browser, "text", "/new"), " No commits yet")
  has(key(browser, ctrl_l), "no commit to show")
  check(#splits == n)
  key(browser, "clear")
  key(browser, "first")
  local _, head_args = open_child(browser, ctrl_l)
  check(head_args.log_ref == "abc12345" and head_args.log_label == "HEAD")
  has(key(browser, "tab"), "ahead 1")
  has(screen(browser), "3 branches")
  has(screen(browser), "Remotes")
  check(not screen(browser):find("HEAD", 1, true))
  has(key(browser, "text", "feature"), "feature/ui")
  local branch_log, branch_args = open_child(browser)
  check(browser:selection_value() == "feature/ui")
  check(scoped and branch_args.log_ref == "refs/heads/feature/ui")
  has(screen(branch_log), "Git Log  feature/ui")
  key(branch_log, "text", "Be")
  key(branch_log, "backspace")
  check(branch_log:search_box().value == "B")
  key(branch_log, "backspace")
  key(branch_log, "backspace")
  check(not branch_log.closed and branch_log:search_box().value == "")
  key(branch_log, "quit")
  check(branch_log.closed and not browser.closed)
  key(browser, "clear")
  has(key(browser, "backtab"), " HEAD ✓")
  key(browser, "down")
  local child_files, files_args = open_child(browser)
  check(files_args.path == "/linked tree" and child_files.status.id == "worktree-files-view")
  has(terminal_output[#terminal_output], "\27]7;file:///linked%20tree\27\\")
  local child_screen = screen(child_files)
  has(child_screen, "/linked tree")
  check(not child_screen:find("Worktrees", 1, true))
  has(key(child_files, "tab"), "All refs")
  has(key(child_files, "tab"), "3 branches")
  has(key(child_files, "refresh"), "3 branches")
  has(key(child_files, "tab"), "/linked tree")
  has(key(child_files, "backtab"), "3 branches")
  key(child_files, "tab")
  local branch_tab = child_files.body[1].hits[3]
  has(key(child_files, "click", 1, branch_tab[1]), "3 branches")
  key(child_files, "tab")
  check(not key(child_files, "backspace"):find("Git Log", 1, true))
  has(key(browser, "source"), "Git Log")
  has(key(browser, "tab"), "  Bea")
  key(browser, "clear")
  empty = true
  has(key(browser, "refresh"), "No commits yet")
  empty = false
  has(key(browser, "refresh"), "Merge UI")
  check(browser.pulse_start)
  for _ = 1, 4 do
    for _, w in ipairs({ 1, 7, 18, 25, 33, 40, 54, 80, 120 }) do
      screen(browser, w, 2)
      screen(browser, w, 8)
      screen(browser, w, 18)
    end
    key(browser, "tab")
  end
  long = true
  has(key(browser, "refresh"), "1/100+")
  has(key(browser, "more"), "1/110")
  key(browser, "refresh")
  has(key(browser, "last"), "Commit 110")
  has(key(browser, "click", 1, 80), "Commit 110")
  has(key(browser, "click", 2, 47), "Commit 110")
  has(key(browser, "click", 1, 47), "Remotes")
end

-- The browser picker keeps its query and editing focus while reloading history.
do
  local visits = 0
  local picker = launch("browser", {
    exec = function(argv)
      assert(argv[1] == "python3" and argv[3] == "list")
      visits = visits + 1
      return { ok = true, stdout = "addresses" }
    end,
    json = { decode = function() return { { url = "https://example.org/" .. visits } } end },
  })
  has(screen(picker), "example.org/1")
  check(picker:selection_value() == "https://example.org/1")
  local field = picker.focus
  key(picker, "text", "example")
  picker.pulse_start = nil
  has(key(picker, "refresh"), "example.org/2")
  check(picker:selection_value() == "example", "The address field copies its typed value")
  check(picker.pulse_start and picker.focus == field and field.value == "example")
  key(picker, "down")
  check(picker:selection_value() == "https://example.org/2", "The history list copies the selected URL")
  key(picker, "text", ".org")
  check(picker.focus == field and field.value == "example.org")
  key(picker, "quit")
  check(field.value == "" and not picker.closed)
  local chosen
  key(picker, "text", "absent.invalid")
  local no_matches = screen(picker, 32, 10)
  has(no_matches, "↵ Open")
  check(not no_matches:find("⌃P Pin", 1, true) and not no_matches:find("⌃D Remove", 1, true))
  key(picker, "quit")
  local addresses = picker.body[3]
  function addresses:on_open(item) chosen = item.url end
  key(picker, "click", 3, 6)
  check(not chosen, "URL section heading is not an address")
  for row in pairs(addresses.preview_hits) do key(picker, "click", row + 2, 6) break end
  check(chosen == "https://example.org/2", "Single-click picker still opens an address")
end

local created, changed, saved_at = 1700000000, 1700100000, 1700300000
local function note_date(v) return os.date("%d %b %Y", v) end
local notes = {
  { id = "a", text = "first\ncontinued", created_at = created, updated_at = changed },
  { id = "b", text = "second" },
}
local revision, copied, pasted, deleted = 1
local blocks = {}
local split, split_error
local notes_host = {
  json = { decode = function() return notes end, encode = function(edit) return edit end },
  exec = function(argv, opts)
    if argv[1] == "sh" then
      copied = opts.stdin
    elseif argv[4] == "edit" then
      local edit = opts.stdin
      for _, note in ipairs(notes) do
        if note.id == edit.id and note.text == edit.original then
          note.text, note.updated_at, revision = edit.text, saved_at, revision + 1
          return { ok = true }
        end
      end
      return { ok = false, stderr = "Edit conflict" }
    else
      assert(argv[4] == "delete")
      deleted = opts.stdin
      notes, revision = {}, revision + 1
    end
    return { ok = true }
  end,
  session = {
    new_split = function(options)
      if split_error then return nil, split_error end
      check(not split, "One editor per open action")
      split = options
      return {}
    end,
    list_blocks = function() return { blocks = blocks } end,
    focus_block = function() return {} end,
  },
  block = { call = function(_, method)
    if method == "program_status" then return { records = {} } end
    if method == "process" then return { foreground = { name = "zsh" } } end
    assert(method == "modes")
    return { modes = { { number = 2004, set = true } } }
  end },
  call = function(method, args)
    assert(method == "block.event" and args.event.type == "paste")
    pasted = args.event.payload.text
    return {}
  end,
}
local notes_file = {
  open = function()
    return { read = function() return tostring(revision) end, close = function() end }
  end,
}
local notes_list = launch("notes", notes_host, notes_file)
local function open_note(id, action)
  key(notes_list, action or "open", 2, 6)
  check(split and split.anchor_id == "viewer" and split.focus)
  check(split.direction == "vertical" and split.side == "after" and split.ratio == 0.45)
  local block = split.layout.block
  split = nil
  check(block.flavor == "com.superlogical.terminal.shell" and block.label == "Note editor")
  local command = block.options.command
  local args = command[4]
  check(command[3] == "notes" and args.note_id == id and not args.text and not args.title)
  check(args.source_block == "fixture" and args.path == "notes" and args.store == "store")
  local child = launch("notes", setmetatable({}, { __index = notes_host }), notes_file, args)
  check(child.status.id == "note-editor" and not child:search_box())
  check(notes_list.status.id == "notes-view" and not notes_list.closed)
  return child
end
common(notes_list)
searchable(notes_list)
has(key(notes_list, "text", "CONTINUED"), "1/1")
split_error = "Cannot split here"
has(key(notes_list, "open"), split_error)
split_error = nil
local filtered = open_note("a")
key(filtered, "discard")
check(not filtered.closed)
key(filtered, "quit")
check(filtered.closed and notes_list.body:current().id == "a")
has(screen(notes_list), "  CONTINUED")
key(notes_list, "clear")
notes_list.pulse_start = nil
notes_list:on_tick(os.time())
check(not notes_list.pulse_start, "Unchanged notes should not flash")
key(notes_list, "refresh")
check(notes_list.pulse_start)
local overview = screen(notes_list)
has(overview, "\n    continued")
has(overview, "\n   second")
has(overview, " " .. note_date(created))
has(overview, " " .. note_date(changed))
has(screen(notes_list, 35, 15), " " .. note_date(changed))
screen(notes_list)
has(key(notes_list, "copy"), "Copied")
check(copied == "continued")
key(notes_list, "click", 2, 6)
check(not split, "Clicking a preview selects the note")
local notes_app = open_note("a", "click")
local opened = screen(notes_app)
has(opened, "  first" .. string.rep(" ", 72) .. "\n" .. string.rep("─", 80) .. "\n continued")
has(opened, "F1 Keys  ↑ Title")
has(opened, "Created " .. note_date(created))
has(opened, "Updated " .. note_date(changed))
has(opened, os.date("%H:%M", changed))
for _, width in ipairs({ 20, 24, 32, 47, 58, 60, 61, 80 }) do
  local detail = screen(notes_app, width, 14)
  has(detail, "Created " .. note_date(created))
  has(detail, "Updated " .. note_date(changed))
end
has(screen(notes_app, 5, 5), "2:1")
has(key(notes_app, "help"), "Keyboard shortcuts")
has(key(notes_app, "help"), "continued")
has(key(notes_app, "copy"), "Copied")
check(copied == "continued")
notes_app.focus.on_copy = function(_, text) copied = text return true end
key(notes_app, "select_right")
key(notes_app, "select_right")
has(key(notes_app, "copy"), "Copied")
check(copied == "co")
key(notes_app, "cut")
check(notes_app.focus.value == "first\nntinued")
key(notes_app, "undo")
check(notes_app.focus:selected_text() == "co")
key(notes_app, "left")
has(key(notes_app, notes_app:binding("\16")), "No work pane")
check(notes_app.keys.j == nil and notes_app.keys["?"] == nil)
key(notes_app, "delete")
check(not deleted)
key(notes_app, "undo")
key(notes_app, "insert", "jk?G\n")
has(key(notes_app, "copy"), "Copied")
check(copied == "jk?G\ncontinued")
blocks = {
  { placement = "placed", block_id = "viewer", window_id = "tab" },
  { placement = "placed", block_id = "fixture", window_id = "tab", creator_name = "com.superlogical.terminal" },
}
has(key(notes_app, notes_app:binding("\22")), "Copied and pasted")
check(pasted == copied)
has(key(notes_app, "save"), "Saved")
has(screen(notes_app), "Updated " .. note_date(saved_at))
has(screen(notes_app), "Created " .. note_date(created))
check(notes[1].text == "first\njk?G\ncontinued")
key(notes_app, "document_start")
key(notes_app, "text", "A ")
key(notes_app, "quit")
check(notes_app.closed and not notes_list.closed)
notes_list:on_tick(os.time())
local updated = screen(notes_list)
has(updated, "A first")
has(updated, "\n    jk?G")
has(updated, "\n    continued")
check(notes[1].text == "A first\njk?G\ncontinued" and not notes_list.closed)
key(notes_list, "down")
has(key(notes_list, "copy"), "body is empty")
check(copied == "jk?G\ncontinued")
notes_app = open_note("b")
has(screen(notes_app), "Created —")
notes, revision = { { id = "b", text = "Title\nsecond edited" } }, revision + 1
notes_app.pulse_start = nil
notes_app:on_tick(os.time())
check(notes_app.pulse_start)
has(screen(notes_app), "second edited")
key(notes_app, "last")
key(notes_app, "text", " locally")
notes, revision = { { id = "b", text = "other edit" } }, revision + 1
notes_app:on_tick(os.time())
has(screen(notes_app), "second edited locally")
has(key(notes_app, "quit"), "Edit conflict")
key(notes_app, "copy")
check(copied == "second edited locally")
has(key(notes_app, "discard"), "again")
key(notes_app, "discard")
check(not notes_app.closed and notes_app.focus.value == "other edit")
key(notes_app, "quit")
check(notes_app.closed and not notes_list.closed and not split)
notes_list:on_tick(os.time())
has(screen(notes_list), "other edit")
has(key(notes_list, "delete"), "Deleted")
check(deleted == "b")
has(screen(notes_list), "0/0")
has(screen(notes_list), "Add Note")
notes, revision = { { id = "c", text = "Title", created_at = created, updated_at = created } }, revision + 1
notes_list:on_tick(os.time())
has(screen(notes_list), " " .. note_date(created))
notes_app = open_note("c")
local fresh = screen(notes_app)
has(fresh, "F1 Keys  ↓ Body")
has(fresh, "Created " .. note_date(created))
check(not fresh:find("Updated", 1, true))

has(key(notes_app, "down"), "F1 Keys  ↑ Title")
check(notes_app.focus.value == "Title")
key(notes_app, "up")
key(notes_app, "open")
check(notes_app.focus.active == notes_app.focus.title and notes_app.focus.value == "Title")
key(notes_app, "click", 3, 1)
check(notes_app.focus.active == notes_app.focus.body and notes_app.focus.value == "Title")
key(notes_app, "text", "body")
key(notes_app, "help")
key(notes_app, "quit")
check(not notes_app.closed and notes[1].text == "Title")
key(notes_app, "quit")
check(notes_app.closed and notes[1].text == "Title\nbody")
notes_list:on_tick(os.time())
has(screen(notes_list), "    body")
local clean, dirty = open_note("c"), open_note("c")
screen(dirty)
key(dirty, "text", "draft ")
key(notes_list, "delete")
clean:on_tick(os.time())
dirty:on_tick(os.time())
check(clean.closed and not dirty.closed and not notes_list.closed)
has(screen(dirty), "draft body")
has(screen(dirty), "Deleted elsewhere")
check(not split, "Refreshing an editor must not open another pane")

-- Run the registered actions without touching the user's Notes or clipboard.
do
  local actions, bindings, saved = {}, {}, {}
  local input, selection, copy_error
  local title, prompts = nil, 0
  local clip, revision, copies, reads, opens = "previous\nclipboard", 1, 0, 0, 0
  local source = { block_id = "terminal", window_id = "tab" }
  local ctx = { block_id = source.block_id, session_id = "test", client_id = "mac" }
  local host = {
    action = function(action) actions[action.name] = action.run end,
    bind = function(key, name) bindings[key] = name end,
    ui = { input = function(opts)
      if opts.title == "Note Title" then
        assert(opts.value == "Unnamed" and opts.confirm == "Save Note")
        prompts = prompts + 1
        return title, "cancelled"
      end
      assert(opts.title == "Add Note" and opts.confirm == "Next")
      return input, "cancelled"
    end },
    json = { decode = function(data) return data end },
    exec = function(argv, opts)
      if argv[1] == "python3" then
        assert(argv[2] == "store" and argv[4] == "add")
        saved[#saved + 1] = opts.stdin
        return { ok = true }
      end
      assert(argv[1] == "/usr/bin/osascript")
      local result = { revision = tostring(revision) }
      if argv[6] ~= "revision" and argv[6] ~= result.revision then
        reads, result.text = reads + 1, clip
      end
      return { ok = true, stdout = result }
    end,
    call = function(method, opts)
      assert(method == "client.perform" and opts.action == "pane.copy" and opts.block_id == source.block_id)
      copies = copies + 1
      if copy_error then return nil, copy_error end
      if selection then clip, revision = selection, revision + 1 end
      return {}
    end,
  }
  local pane = {
    find = function(_, blocks) if blocks[2] then return "notes" end end,
    close = function(_, current, id)
      check(current == source and id == "notes")
      return { closed = id }
    end,
    open = function(_, _, args, opts)
      assert(args.source_block == source.block_id and opts.focus == false)
      opens = opens + 1
    end,
  }
  local sidebar = {
    new = function() return pane end,
    source = function() return source, { source, opens > 0 and "notes" } end,
    is_terminal = function(block) return block == source end,
  }
  local file = assert(io.open(root .. "/plugins/notes/init.lua"))
  local plugin = assert((loadstring or load)("local rex = ...\n" .. file:read("*a"), "@notes"))(host)
  file:close()
  plugin.setup{ sidebar = sidebar, store = "store", capture_key = "capture", key = "toggle" }
  check(bindings.capture == "save_note" and bindings.toggle == "open_notes")
  local capture = actions[bindings.capture]
  local ok, err = pcall(capture, ctx)
  check(not ok and err:find("Select text") and reads == 0 and #saved == 0 and opens == 0)
  check(actions.add_note(ctx) == nil)
  input = "  \t"
  check(actions.add_note(ctx) == nil and #saved == 0 and prompts == 0)
  input = "  A quick note ✓  "
  check(actions.add_note(ctx) == nil and #saved == 0 and opens == 0)
  title = "  Quick note  "
  check(actions.add_note(ctx).saved and saved[1] == "Quick note\n" .. input and reads == 0)
  title = "Unnamed"
  check(actions.add_note_from_clipboard(ctx).saved and saved[2] == "Unnamed\n" .. clip and copies == 1)
  copy_error = "Copy failed"
  check(not pcall(capture, ctx) and #saved == 2)
  copy_error, selection = nil, clip
  title = "  "
  check(capture(ctx).saved and saved[3] == "Unnamed\n" .. selection)
  selection = "new\nselection\n"
  title = "Selected"
  check(capture(ctx).saved and saved[4] == "Selected\n" .. selection)
  title = nil
  check(actions.add_note_from_clipboard(ctx) == nil and capture(ctx) == nil)
  clip = nil
  check(not pcall(actions.add_note_from_clipboard, ctx) and #saved == 4 and opens == 1 and prompts == 7)
  check(actions.open_notes(ctx).closed == "notes")
end

local child = "python3.12"
local no_dirs, procfs = false, false
local function process(pid, parent, cmd)
  local usage = pid == 110 and "115.2" or "2.1"
  local status = pid == 110 and "R+" or "S"
  return ("%d %d %s 4096 %s 00:01 Mon Feb  1 01:02:03 2021 %s\n"):format(pid, parent, usage, status, cmd)
end
local detail_split, split_failure
local process_host = {
  session = { new_split = function(opts)
    if split_failure then return nil, split_failure end
    detail_split = opts
    return { block_ids = { "child" } }
  end },
  block = { call = function() return { foreground = { pid = 100 } } end },
  exec = function(cmd)
    if cmd[1] == "lsof" then
      assert(cmd[7] == "cwd,txt" and cmd[8] == "-F0pfn")
      if procfs then return nil end
      return { ok = not no_dirs, stdout = no_dirs and "" or
        "p100\0\nfcwd\0n/projects/demo folder\0\nftxt\0n/opt/My Tools/root\0\nftxt\0n/usr/lib/dyld\0\np110\0\nfcwd\0n/projects/demo folder/tools\0\n" }
    end
    if cmd[1] == "sh" and procfs then
      assert(cmd[3]:find("/proc/$pid/exe", 1, true))
      return { ok = true, stdout = "p100\0fcwd\0n/projects/demo\0ftxt\0n/usr/local/bin/root\0" }
    end
    assert(cmd[1] == "/bin/ps", "unexpected command")
    if cmd[2] == "-p" then
      check(cmd[3] == "110")
      return { ok = true, stdout = " Mon Feb  1 01:02:03 2021 developer 100 0 2097152 1:23.45 ttys003\n" }
    end
    if cmd[2] == "-ww" then
      return { ok = true, stdout =
        "100 Mon Feb  1 01:02:03 2021 root --watch files\n" ..
        "110 Mon Feb  1 01:02:03 2021 python3.12 server.py --port 3000 --token example-value\n" ..
        "120 Mon Feb  1 02:02:03 2021 mismatched process\n" }
    end
    return { ok = true, stdout = process(100, 1, "root") .. process(110, 100, "/usr/bin/" .. child) .. process(120, 110, "leaf") }
  end,
}
local processes = launch("processes", process_host)
common(processes)
searchable(processes)
check(processes.pulse_start, "Automatic processes refresh")
processes.pulse_start = nil
key(processes, "refresh")
check(processes.pulse_start, "Manual processes refresh")
has(screen(processes), "Elapsed")
local wide = screen(processes, 150, 18)
local rows = processes:frame(150, 18)
local function plain_row(i) return (rows[i]:gsub("\27%[[%d;]*m", "")) end
has(plain_row(2), "/opt/My Tools/root --watch files")
has(plain_row(2), " /projects/demo folder")
has(plain_row(3), " python3.12")
has(plain_row(4), "/usr/bin/python3.12 server.py --port 3000 --token …")
has(plain_row(4), " /projects/demo folder/tools")
has(plain_row(5), "leaf")
check(not wide:find("dyld", 1, true))
for i = 1, 6 do check(processes.focus.preview_hits[i] == math.ceil(i / 2)) end
check(not processes.focus.preview_hits[7])
has(wide, "\n Started 01 Feb 2021  01:02:03")
has(wide, "↵ Details")
check(not wide:find("⌃K KILL", 1, true), "Root processes cannot be signalled")
check(not wide:find("⌃D", 1, true))
check(processes:binding("\4") == nil and processes:binding("[100;5u") == nil)
check(processes:binding("\r") == "open" and processes:binding("[13u") == "open")
has(wide, "Sampled")
has(wide, " python3.12")
has(wide, "● Running  R+")
has(wide, "● Sleeping")
has(wide, "115.2%")
has(wide, "██")
has(wide, "root --watch files")
has(wide, "/projects/demo folder/tools")
has(wide, "server.py --port 3000 --token …")
check(not wide:find("example-value", 1, true))
check(not wide:find("mismatched process", 1, true))
has(wide, "Command unavailable")
has(wide, "Directory unavailable")
no_dirs = true
key(processes, "refresh")
has(screen(processes, 150, 18), "Directory unavailable")
has(screen(processes, 150, 18), "/usr/bin/python3.12 server.py")
no_dirs, procfs = false, true
key(processes, "refresh")
has(screen(processes, 150, 18), "/usr/local/bin/root --watch files   /projects/demo")
procfs = false
key(processes, "refresh")
has(key(processes, "click", 4, 9), "2/3")
check(not detail_split)
key(processes, "release", 4, 9)
processes:on_tick(os.time())
screen(processes)
key(processes, "click", 3, 9)
check(detail_split.layout.block.options.command[4].detail_pid == 110, "Open the same process across a refresh")
detail_split = nil
do
  has(key(processes, processes:binding("\r")), "2/3")
  check(detail_split.anchor_id == "viewer" and detail_split.focus and detail_split.direction == "vertical")
  check(detail_split.side == "after" and detail_split.ratio > 0 and detail_split.ratio < 1)
  local block = detail_split.layout.block
  check(block.flavor == "com.superlogical.terminal.shell" and block.label:find("110"))
  local params = block.options.command[4]
  check(params.detail_pid == 110 and params.source_block == "fixture" and params.detail_identity == processes.focus:current().identity)
  check(not params.args and not params.cwd and #processes.pages == 0)
  local sent = {}
  local pane = launch("processes", {
    block = process_host.block,
    exec = function(cmd)
      if cmd[1] ~= "/bin/kill" then return process_host.exec(cmd) end
      sent[#sent + 1] = table.concat(cmd, " ")
      return { ok = true }
    end,
  }, nil, params)
  check(pane.status.id == "process-details")
  check(not pane:binding("q") and not pane:binding(" "))
  key(pane, "backspace")
  check(not pane.closed)
  check(tostring(pane:selection_value()) == "110" and pane:selection_value() == processes:selection_value())
  local detail = screen(pane, 92, 32)
  for _, part in ipairs({ "PID 110", "● Running", "Working directory", "/projects/demo folder/tools",
    "Parent PID", "100  root", "CPU time", "1:23.45", "Virtual", "2.0G", "developer", "ttys003",
    "Children", "leaf", "PID 120", "/usr/bin/python3.12 server.py --port 3000 --token …" }) do
    has(detail, part)
  end
  check(not detail:find("example-value", 1, true))
  has(detail, "⌃X TERM")
  has(detail, "⌃K KILL")
  check(pane:binding("\24") == "TERM" and pane:binding("[120;5u") == "TERM")
  check(pane:binding("\11") == "KILL" and pane:binding("[107;5u") == "KILL")
  has(key(pane, pane:binding("\24")), "y Send TERM to 110")
  key(pane, pane:binding("\22"))
  key(pane, pane:binding("y"))
  check(#sent == 0, "Copy-to-pane cannot leave an invisible signal confirmation armed")
  key(pane, pane:binding("\24"))
  key(pane, pane:binding("n"))
  check(#sent == 0)
  for _, signal in ipairs({ "TERM", "KILL" }) do
    has(key(pane, signal), "y Send " .. signal .. " to 110")
    has(key(pane, pane:binding("y")), "Sent " .. signal .. " to PID 110")
    check(sent[#sent] == "/bin/kill -" .. signal .. " 110")
  end
  key(pane, "KILL")
  child = "reused"
  has(key(pane, "confirm"), "Process changed or exited")
  check(#sent == 2)
  child = "python3.12"
  key(pane, "refresh")
  for _, w in ipairs({ 1, 6, 24, 70, 150, 38 }) do screen(pane, w, 9) end
  pane:handle("last")
  has(screen(pane, 38, 9), "PID 120")
  pane:handle("refresh")
  has(screen(pane, 38, 9), "PID 120")
  child = "other"
  has(key(pane, "refresh"), "Process exited or changed")
  check(not key(pane, "TERM"):find("y Send", 1, true))
  check(#sent == 2)
  check(not screen(pane, 92, 32):find("other", 1, true))
  child = "python3.12"
  key(pane, "quit")
  check(pane.closed and not processes.closed)
  split_failure = "Split unavailable"
  has(key(processes, "open"), "Split unavailable")
  split_failure = nil
end
has(key(processes, "click", 2, 3), "1/3")
local compact = screen(processes, 36, 14)
has(compact, "Started 01 Feb 2021")
has(compact, "4.0M")
has(compact, "● Sleeping")
check(not compact:find("Sampled", 1, true))
local narrow = screen(processes, 58, 10)
has(narrow, "Elapsed 00:01")
has(narrow, "/usr/bin/python3.12   ")
has(screen(processes, 80, 10), "/opt/My Tools/root   /projects/demo folder")
has(screen(processes, 90, 10), "python3.12")
screen(processes)
detail_split = nil
has(key(processes, "click", 1, 3), "▸  root  +1")
has(key(processes, "click", 1, 3), "1/3")
has(key(processes, "click", 1, 3), "1/1")
check(not detail_split, "Disclosure clicks only toggle the tree")
has(key(processes, "refresh"), "1/1")
has(key(processes, "text", "/usr/bin/"), "1/1")
key(processes, "clear")
has(key(processes, "text", "server.py"), "1/1")
has(screen(processes), "python3.12")
has(key(processes, "refresh"), "server.py")
detail_split = nil
has(key(processes, "open"), "server.py")
check(detail_split.layout.block.options.command[4].detail_pid == 110)
has(key(processes, "quit"), "▸  root  +1")
has(key(processes, "text", "example-value"), "No matches")
key(processes, "clear")
check(processes:binding("\24") == "TERM" and processes:binding("\11") == "KILL")
has(key(processes, "click", 1, 3), "1/3")
for _ = 1, 30 do processes:on_tick(os.time()) end
check(#processes.focus:current().history == 24)
has(screen(processes, 80, 14), string.rep("█", 15))
has(screen(processes, 100, 14), string.rep("█", 19))
screen(processes)

has(key(processes, "TERM"), "Select a running descendant")
has(key(processes, "right"), "2/3")
has(key(processes, "left"), "2/2")
has(key(processes, "right"), "2/3")
has(key(processes, "TERM"), "y Send TERM to 110")
key(processes, "idle")
has(screen(processes), "y Send TERM")
key(processes, "cancel")
key(processes, "KILL")
child = "replaced"
has(key(processes, "confirm"), "Process changed or exited")
processes:on_tick(os.time())
has(screen(processes), "1/3")
check(#processes.focus.items[2].history == 1, "A replacement process must start a fresh history")
has(key(processes, "wheel_down", 2, 2), "3/3")
has(key(processes, "left"), "2/3")
key(processes, "TERM")
screen(processes, 9, 6)
has(key(processes, "confirm"), "Widen the pane")

-- All forward operations are simulated. No real listeners or tunnels are changed.
do
  local forwards, closed, started = {}, {}, {}
  local listening, busy, delay = true, false, false
  local function mapping(id, port, target)
    return { block_id = id, state = "active", direction = "local", listen = "127.0.0.1:" .. port,
      connect = target or "127.0.0.1:8000" }
  end
  local exec = setmetatable({}, { __call = function(_, argv)
    if argv[1] == "uname" then return { ok = true, stdout = "Linux" } end
    if argv[1] == "ss" then
      local tcp = listening and "tcp LISTEN 0 1 0.0.0.0:8000 *:*\n" or ""
      return { ok = true, stdout = tcp .. "udp UNCONN 0 1 127.0.0.1:8001 *:*\n" }
    end
    assert(argv[1] == "rex" and argv[2] == "forward" and argv[5] == "test")
    if argv[3] == "close" then
      for i, m in ipairs(forwards) do
        if m.block_id == argv[6] then
          closed[#closed + 1] = m.block_id
          table.remove(forwards, i)
          return { ok = true }
        end
      end
      error("Unexpected mapping removal")
    end
    assert(argv[3] == "ls")
    return { ok = true, stdout = "fixture" }
  end })
  function exec.start(argv, opts)
    assert(argv[3] == "new" and argv[6] == "-L" and opts.detach)
    started[#started + 1] = argv[7]
    local port = tonumber(argv[7]:match("^127%.0%.0%.1:(%d+):127%.0%.0%.1:8000$"))
    assert(port)
    if not busy and not delay then
      forwards[#forwards + 1] = mapping("t" .. #started, port == 0 and 49152 or port)
    end
    return {
      running = function() return not busy end,
      wait = function() return { ok = false, stderr = "address already in use" } end,
    }
  end
  local ports = launch("ports", {
    exec = exec, json = { decode = function() return { forwards = forwards } end },
  })
  common(ports)
  searchable(ports)
  local grid = ports.focus
  check(ports.pulse_start, "Automatic ports refresh")
  ports.pulse_start = nil
  key(ports, "refresh")
  check(ports.pulse_start, "Manual ports refresh")
  local frame = ports:frame(80, 18)
  has(frame[1], "Protocol")
  has(frame[1], "Mapped port")
  local function right_edge(line, label)
    local plain = line:gsub("\27%[[%d;]*m", "")
    local _, last = plain:find(label, 1, true)
    check(last and ui.width(plain:sub(1, last)) == grid.hits[3][2], "Right-align " .. label)
  end
  right_edge(frame[1], "Mapped port")
  right_edge(frame[2], "—")
  has(frame[2], "0.0.0.0:8000")
  check(ports:selection_value() == "0.0.0.0:8000")
  has(frame[3], "\27[97mUnknown process")
  for _, width in ipairs({ 60, 80, 130 }) do
    local heading, listener = screen(ports, width, 18):match("^([^\n]*)\n([^\n]*)")
    check(heading:match("Process$") and listener:match("Unknown process$"), "Right-align the Process column")
  end
  key(ports, "backspace")
  check(ports:search_box() and #closed == 0, "Unmapped listeners ignore Backspace")
  check(not screen(ports):find("Mappings", 1, true))
  has(key(ports, "text", "8001"), "1/1")
  local filtered = ports:frame(80, 18)
  has(filtered[1], "8001")
  has(filtered[2], "Mapped port")
  has(filtered[3], "UDP")
  has(screen(ports, 18, 10), "8001")
  has(key(ports, "help"), "Keyboard shortcuts")
  has(key(ports, "help"), "8001")
  has(key(ports, "open"), "Rex maps TCP")
  key(ports, "clear")
  key(ports, "first")
  key(ports, "text", "8000")
  key(ports, "click", 3, 8)
  check(not grid.cell_editor)
  key(ports, "release", 3, 8)
  key(ports, "click", 3, 8)
  check(grid.cell_editor and #started == 0, "Double-click enters the filtered row editor")
  key(ports, "text", "7")
  local editing, edit_y, edit_x = ports:frame(80, 18)
  has(editing[1], "8000")
  has(editing[3], "0.0.0.0:8000")
  check(edit_y == 3 and edit_x == grid.hits[3][2] + 1, "Keep the caret after the right-aligned value")
  right_edge(editing[3], "7")
  check(grid.query == "8000" and grid.cell_editor.field.value == "7")
  for _, w in ipairs({ 9, 17, 18, 27, 42, 65 }) do screen(ports, w, 10) end
  local compact, compact_y, compact_x = ports:frame(14, 8)
  has(compact[1], "Port ")
  check(compact_y == 1 and compact_x and ports.focus == grid.cell_editor.field)
  ports:handle("text", "3")
  check(grid.cell_editor.field.value == "73" and grid.query == "8000")
  screen(ports)
  check(ports.focus == grid and grid.cell_editor.field.value == "73")
  key(ports, "cancel")
  screen(ports, 14, 8)
  ports:handle("open")
  screen(ports, 14, 8)
  check(grid.cell_editor and ports.focus == grid.cell_editor.field, "Start editing with the mapped column hidden")
  key(ports, "cancel")
  key(ports, "clear")
  key(ports, "open")
  check(not ports:search_box(), "The inline field owns typed input")
  local lines, y, x = ports:frame(80, 18)
  has(lines[2], "auto")
  right_edge(lines[2], "auto")
  check(y == 2 and x == grid.hits[3][2] - 3, "Start the caret at the aligned placeholder")
  key(ports, "insert", "99999")
  has(key(ports, "open"), "65535")
  key(ports, "select_all")
  key(ports, "insert", "bad")
  check(grid.cell_editor.field.value == "99999")
  key(ports, "text", "4")
  key(ports, "undo")
  key(ports, "right")
  key(ports, "backspace")
  has(ports:frame(80, 18)[2], "9999")
  key(ports, "click", 2, x)
  key(ports, "release", 2, x)
  key(ports, "click", 2, x)
  check(grid.cell_editor and #started == 0, "Double-click inside an editor never submits")
  key(ports, "drag", 2, x + 4)
  key(ports, "release", 2, x + 4)
  check(grid.cell_editor.field:selected_text() == "9999")
  key(ports, "click", 3, x)
  ports:on_tick(os.time() + 5)
  check(grid.index == 1 and grid.cell_editor.field.value == "9999")
  key(ports, "quit")
  check(not grid.cell_editor and not ports.closed and #started == 0)
  key(ports, "open")
  has(key(ports, "open"), "49152")
  check(#grid.rows == 2 and grid:current().mapped == 49152)
  local selected = ports:frame(80, 18)[2]
  right_edge(selected, "49152")
  has(selected, "\27[1;36;100m󰈀  TCP")
  has(selected, "\27[1;32;100m  49152")
  has(selected, "\27[1;97;100mUnknown process")
  key(ports, "down")
  local mapped = ports:frame(80, 18)[2]
  has(mapped, "\27[1;36m󰈀  TCP")
  has(mapped, "\27[1;39m0.0.0.0:8000")
  has(mapped, "\27[1;32m  49152")
  has(mapped, "\27[1;97mUnknown process")
  key(ports, "up")
  has(key(ports, "text", "49152"), "1/1")
  has(key(ports, "backspace"), "⌃D Unmap")
  check(grid.query == "4915" and #closed == 0, "Backspace edits the active filter")
  key(ports, "clear")
  key(ports, "open")
  check(grid.cell_editor.field:selected_text() == "49152")
  key(ports, "insert", "9000")
  busy = true
  has(key(ports, "open"), "address already in use")
  check(#closed == 0 and grid:current().mapped == 49152)
  busy, delay = false, true
  key(ports, "open")
  key(ports, "insert", "9001")
  key(ports, "open")
  check(#closed == 0, "Keep the old port live until its replacement is active")
  forwards[2] = mapping("replacement", 9001)
  key(ports, "refresh")
  check(closed[1] == "t1" and grid:current().mapped == 9001)
  forwards[2] = mapping("extra", 9002)
  forwards[3] = mapping("orphan", 9003, "127.0.0.1:3210")
  key(ports, "refresh")
  check(#grid.rows == 4)
  has(screen(ports), "Mapping only")
  has(key(ports, "delete"), "Close 127.0.0.1:9001")
  key(ports, "cancel")
  check(#closed == 1)
  key(ports, "open")
  key(ports, "backspace")
  has(key(ports, "open"), "Close?")
  key(ports, "open")
  check(closed[2] == "replacement" and forwards[1].block_id == "extra")
  has(key(ports, "first"), "⌫ Unmap")
  local removed = key(ports, ports:binding("\127"))
  check(not removed:find("Close?", 1, true) and ports:search_box(), "Backspace must skip confirmation")
  check(#closed == 3 and closed[3] == "extra" and not grid:current().mapping)
  key(ports, "first")
  key(ports, "open")
  listening = false
  has(key(ports, "open"), "That listener closed")
  check(#started == 3)
  key(ports, "last")
  forwards[1].connect = "127.0.0.1:3211"
  has(key(ports, "backspace"), "Mapping changed or closed")
  check(#closed == 3)
  key(ports, ports:binding("\20"))
  has(screen(ports), "↑")
  has(key(ports, ports:binding("\2")), "↓")
end

do
  local request, paged
  local revision, watch_revision, acknowledged = 1, 0, 0
  local feeds = { inbox = {}, ready = {}, scopes = {}, conflicts = {}, artifacts = {} }
  local function item(id, kind, title, description, parent, total, status)
    return { id = id, kind = kind, title = title, description = description, parent = parent,
      completed = 0, total = total, effective_status = status or "open", status = status or "",
      agent = "Planner", block_id = "block:planner", owner_agent = "", owner_block = "", watching = false }
  end
  local project = item(1, "project", "Rex", "Shared toolkit", nil, 1)
  local lane = item(3, "lane", "Design", "Approve the mockups", 1, 1)
  local task = item(4, "task", "Review", "Check the small pane", 3, 0, "in review")
  task.owner_agent, task.owner_block = task.agent, task.block_id
  lane.last_child, task.last_child, task.lane = true, true, lane.id
  local other = item(2, "project", "Website", "Content", nil, 0)
  local comment = item(5, "comment", "", "Narrow layout ready", task.id, 0)
  local by_id = { project, other, lane, task, comment }
  local event = { action = "updated", kind = "task", item = task.id, agent = "Reviewer",
    block_id = "block:review", at = "2026-01-02T12:34:56Z" }
  local events = {
    { id = 2, item = 4, kind = "task", action = "updated", changes = { status = { before = "todo", after = "done" } },
      agent = "Reviewer", block_id = "block:review", at = "2026-01-02T12:34:56.000Z" },
    { id = 1, item = 1, kind = "project", action = "created", changes = {},
      agent = "Planner", block_id = "block:plan", at = "2026-01-01T01:02:03.000Z" },
  }
  local contributions = {
    { id = 2, kind = "task", item = 4, subject_id = 4, subject_kind = "task", subject_title = "Review",
      at = "2026-01-02T12:34:56Z", agent = "Reviewer", block_id = "block:review", category = "handoff",
      summary = "Took over task", detail = "", previous_owner = { agent = "Planner", block_id = "block:plan" } },
    { id = 1, kind = "project", item = 1, subject_id = 1, subject_kind = "project", subject_title = "Rex",
      at = "2026-01-01T01:02:03Z", agent = "Planner", block_id = "block:plan", category = "work",
      summary = "Created project", detail = "" },
  }
  local function reply()
    if request.op == "event" then
      for _, entry in ipairs(events) do if entry.id == request.id then return entry end end
      for _, entry in ipairs(feeds.inbox) do if entry.id == request.id then return entry end end
    elseif request.op == "watch" or request.op == "unwatch" then
      by_id[request.id].watching = request.op == "watch"
      watch_revision = watch_revision + 1
      return {}
    elseif request.op == "ack" then
      acknowledged = request.cursor
      watch_revision = watch_revision + 1
      return {}
    end
    local data = { revision = revision, watch_revision = watch_revision }
    if request.since == revision and request.since_watch == watch_revision then return data end
    data.item = by_id[request.id]
    if request.tab == "details" then return data end
    if request.tab == "timeline" then
      data.items = request.actor_event and { contributions[1] } or contributions
      return data
    end
    if feeds[request.tab] then
      local rows = {}
      local cursor = request.cursor or 0
      if request.tab == "inbox" then cursor = math.max(cursor, acknowledged) end
      for _, entry in ipairs(feeds[request.tab]) do
        if entry.id > cursor then
          if #rows == request.limit then data.next_cursor = rows[#rows].id break end
          rows[#rows + 1] = entry
        end
      end
      data.items = rows
      return data
    end
    local rows = { project, lane, task, other }
    if request.folded == "1" then rows = { project, other } end
    if request.folded == "3" then rows = { project, lane, other } end
    if request.tab == "history" then
      rows = events
    elseif request.id then
      rows = {}
      if request.tab == "work" then
        for _, child in ipairs(by_id) do
          if child.parent == request.id then rows[#rows + 1] = child end
        end
      end
    elseif paged and not request.folded then
      if request.cursor == lane.id then
        data.context, data.items = { project, lane }, { task, other }
      else
        data.items, data.next_cursor = { project, lane }, lane.id
      end
      return data
    end
    data.items = rows
    return data
  end
  task.recent_comments = { { agent = "Builder", body = "Narrow layout ready" } }
  task.recent_history = { event }
  local split, split_error
  local parents = {}
  local function start(options)
    local host = {
      exec = function() return { ok = true, stdout = "board" } end,
      json = { encode = function(args) request = args return args.op end, decode = reply },
    }
    host.session = { new_split = function(spec)
      check(spec.anchor_id == host.block_id and spec.direction == "vertical" and spec.side == "after" and spec.focus)
      if split_error then return nil, split_error end
      split = spec
      return { block_ids = { "child" } }
    end }
    local app = launch("tasks", host, nil, options)
    host.block_id = "pane-" .. #parents
    return app
  end
  local board = start({ store = "store", source_block = "fixture", source_label = "Planner" })
  local function open_child(row, target, action)
    local selected = board.focus:current()
    split = nil
    if row then
      key(board, "click", row, 10)
      check(not split)
      key(board, "release", row, 10)
      key(board, "click", row, 10)
    else
      key(board, action or "open")
    end
    local block = assert(split).layout.block
    local args = block.options.command[4]
    target = target or selected.id
    check(block.flavor == "com.superlogical.terminal.shell" and block.label:find("#" .. target, 1, true))
    check(args.store == "store" and args.source_block == "fixture" and args.source_label == "Planner")
    check(block.options.command[3] == "tasks" and not args.location and not args.description)
    check((args.entry_id or args.event_id or args.record_id) == target and board.focus:current() == selected)
    parents[#parents + 1] = board
    board = start(args)
    check(board.status.id == (args.event_id and "tasks-event" or args.entry_id and "tasks-entry" or "tasks-record"))
    return screen(board)
  end
  local function close_child()
    key(board, "quit")
    check(board.closed)
    board = assert(table.remove(parents))
    check(not board.closed)
    return screen(board)
  end
  local local_board = board
  board = start({ store = "store", board = "shared", source_block = "fixture", source_label = "Planner" })
  check(request.board == "shared" and board.status.id == "tasks-view-shared")
  open_child()
  check(request.board == "shared" and split.layout.block.options.command[4].board == "shared")
  close_child()
  board = local_board
  has(screen(board):match("^[^\n]*"), "Progress")
  check(not screen(board):find("Agent Tasks", 1, true))
  searchable(board)
  has(key(board, "text", "toolkit"), "1/1")
  has(screen(board), "Rex")
  split_error = "Cannot allocate pane"
  has(key(board, "open"), split_error)
  check(board.focus:current() == project and board:search_box().value == "toolkit")
  split_error = nil
  has(open_child(3), "Shared toolkit")
  close_child()
  check(board.focus:current() == project and board:search_box().value == "toolkit")
  has(key(board, "tab"), "1/2")
  check(board:search_box().value == "")
  local log = screen(board, 100, 18)
  for _, text in ipairs({ "Item", "Change", "UTC", "Agent", "updated → done", "2026-01-02 12:34:56" }) do
    has(log, text)
  end
  has(key(board, "text", "Reviewer"), "1/1")
  has(screen(board):match("^[^\n]*"), "History")
  key(board, "clear")
  key(board, board:binding("\20"))
  check(board.focus.sorted == 1)
  key(board, board:binding("\2"))
  check(board.focus.desc)
  has(open_child(4), "block:review")
  has(screen(board), "todo → done")
  close_child()
  for _, width in ipairs({ 12, 32, 50 }) do screen(board, width, 10) end
  key(board, "backtab")
  has(key(board, "left"), "1/2")
  has(key(board, "right"), "1/4")
  has(key(board, "right"), "lane #3")
  has(key(board, "right"), "task #4")
  local preview = screen(board, 80, 24)
  has(preview, "└─ ◎ Review")
  has(preview, "Check the small pane")
  has(preview, "Narrow layout ready")
  has(preview, "task #4 updated")
  check(preview:match("task #4[^\n]*\n *\nCheck the small pane[^\n]*\n *\nComment"))
  check(preview:match("Narrow layout ready[^\n]*\n *\nHistory"))
  local original = task.description
  local paragraphs = {}
  for i = 1, 16 do paragraphs[i] = "Description line " .. i end
  task.description = table.concat(paragraphs, "\n")
  task.recent_comments[1].body = "Narrow layout ready\nChecked the footer."
  board.pulse_start = nil -- Compare the layout with the refresh animation at rest.
  local compact = screen(board, 44, 14)
  has(compact, "└─ ◎ Review")
  has(compact, "Description line 1")
  has(compact, "Narrow layout ready")
  has(compact, "task #4 updated")
  check(not compact:find("Description line 16", 1, true))
  local tall = screen(board, 44, 40)
  has(tall, "Description line 16")
  has(tall, "Checked the footer.")
  has(tall, "task #4 updated")
  has(tall, "Website") -- Lending spare space still leaves every tree row visible.
  check(screen(board, 44, 14) == compact, "Resizing back should restore the compact preview")
  task.description = original
  has(open_child(), "Recent comments")
  local function check_record_tabs(record)
    local header = board:frame(100, 32)[1]
    local tabs = board.body[2]
    for offset = 1, #tabs.items do
      local i = offset % #tabs.items + 1
      board:handle("click", 3, tabs.hits[i][1])
      local frame = board:frame(100, 32)
      check(request.id == record.id and request.tab == tabs.items[i].key)
      check(frame[1] == header, "Switching tabs moved or changed the record heading")
      check(frame[2]:match("^%s*$"), "Leave a blank row between the record title and tabs")
      has(frame[3], tabs.items[i].label)
      has(frame[4], "─")
      if request.tab == "details" then has(table.concat(frame, "\n"), record.description) end
      check(not frame[1]:find(record.description, 1, true))
    end
  end
  check_record_tabs(task)
  local styled = table.concat(board:frame(100, 32), "\n")
  has(styled, ui.paint(ui.style("title"), "Recent comments"))
  has(styled, ui.paint(ui.style("special"), "◎ In review"))
  has(styled, ui.paint(ui.style("info"), "Builder"))
  has(styled, ui.paint(ui.style("muted"), task.block_id))
  has(screen(board, 100, 32), "Claimed and last updated by Planner")
  has(styled, ui.paint(ui.style("muted"), "Reviewer · 2026-01-02 12:34:56 UTC"))
  key(board, "tab")
  open_child()
  check_record_tabs(comment)
  close_child()
  key(board, "backtab")
  has(key(board, "backtab"), "Change")
  check(request.id == task.id and request.tab == "history")
  has(close_child(), "task #4")
  key(board, "left")
  has(key(board, "left"), "2/3")
  has(open_child(), "Approve the mockups")
  check_record_tabs(lane)
  has(close_child(), "2/3")
  key(board, "left")
  local lane_change = { action = "state", kind = "lane", item = lane.id, status = "done",
    agent = event.agent, block_id = event.block_id, at = "2026-01-02T12:34:56.009Z" }
  project.recent_history = { lane_change, event }
  project.recent_comments = { { agent = "Builder", body = string.rep("Review the project ", 9) .. "end", truncated = true } }
  has(open_child(), "Shared toolkit")
  check_record_tabs(project)
  local wide = screen(board, 120, 32)
  check(wide:match("Description[^\n]*Progress"))
  check(wide:match("Recent comments[^\n]*Recent history"))
  has(wide, "end…")
  has(wide, "Lane #3 → Done")
  has(wide, "Task #4 Updated")
  local _, stamps = wide:gsub("2026%-01%-02 12:34:56 UTC", "")
  check(stamps == 1, "One byline per contributor and displayed second")
  lane_change.block_id = "block:another-reviewer"
  key(board, "refresh")
  local _, different = screen(board, 119, 32):gsub("2026%-01%-02 12:34:56 UTC", "")
  check(different == 2, "Separate Rex blocks keep their own history bylines")
  local narrow = screen(board, 42, 48)
  check(not narrow:match("Recent comments[^\n]*Recent history"))
  has(narrow, "end…")
  screen(board, 30, 10)
  board:handle("last")
  has(screen(board, 30, 10), "Task #4")
  board:handle("first")
  has(close_child(), "1/3")
  paged = true
  key(board, "right")
  key(board, "right")
  has(key(board, "next"), "task #4")
  open_child()
  has(screen(board, 80, 28), "Recent history")
  has(close_child(), "p2")
  has(key(board, "left"), "lane #3")
  has(key(board, "left"), "2/3")
  check(not screen(board):find("p2", 1, true))
  for _, size in ipairs({ { 15, 5 }, { 32, 12 }, { 80, 24 } }) do screen(board, size[1], size[2]) end
  other.description = ""
  key(board, "last")
  local function check_placeholders()
    local frame = table.concat(board:frame(80, 32), "\n")
    for _, label in ipairs({ "No description", "No comments yet", "No changes yet" }) do
      has(frame, ui.paint(ui.style("muted"), label))
    end
  end
  check_placeholders()
  open_child()
  check_placeholders()
  local narrow = table.concat(board:frame(9, 40), "\n")
  has(narrow, ui.paint(ui.style("muted"), "descripti"))
  close_child()
  other.description = "No description"
  has(table.concat(board:frame(80, 32), "\n"), ui.paint(ui.style("text"), other.description))
  open_child()
  has(table.concat(board:frame(80, 32), "\n"), ui.paint(ui.style("text"), other.description))
  close_child()

  local function show_tab(name)
    board:frame(150, 28)
    local record = board.status.id == "tasks-record"
    local y = record and 3 or 1
    local tabs = board.body[record and 2 or 1]
    for i, tab in ipairs(tabs.items) do
      if tab.key == name then
        board:handle("click", y, tabs.hits[i][1])
        return screen(board)
      end
    end
    error("Missing tab " .. name)
  end
  local function check_sizes()
    for _, size in ipairs({ { 9, 5 }, { 28, 12 }, { 120, 28 } }) do screen(board, size[1], size[2]) end
  end
  local function centered(message, width, height)
    local frame = board:frame(width, height)
    for _, box in ipairs(board.boxes) do
      if box.node == board.focus then
        local first = box.y + (box.node.columns and 1 or 0)
        local last = box.y + box.h - 1
        local line = frame[math.ceil((first + last) / 2)]:gsub("\27%[[%d;]*m", "")
        check(line:match("^%s*(.-)%s*$") == message, "Expected vertically centered " .. message)
        check(line:find(message, 1, true) == 1 + math.floor((width - ui.width(message)) / 2),
          "Expected horizontally centered " .. message)
        return
      end
    end
    error("Missing active collection")
  end
  local function tick()
    board:on_tick(os.time() + 3)
    return screen(board)
  end
  paged = false
  board = start({ store = "store", source_block = "fixture", source_label = "Planner" })
  screen(board)
  has(show_tab("timeline"), "Previously claimed by Planner")
  has(screen(board, 100, 25), "2026-01-02 UTC")
  has(screen(board, 100, 25), "├─⇄")
  has(screen(board, 32, 18), "Took over task")
  has(board:selection_value(), "#4")
  has(open_child(), "block:review")
  close_child()
  has(open_child(nil, task.id, "root"), task.description)
  close_child()
  key(board, board:binding("\7"))
  check(request.actor_event == 2 and #board.focus.rows == 1)
  has(key(board, "text", "handoff"), "Took over task")
  key(board, "clear")
  key(board, board:binding("[103;5u"))
  check(request.actor_event == nil and #board.focus.rows == 2)
  show_tab("tree")
  project.coordinator = { agent = "Lead", block_id = "block:lead" }
  has(open_child(), "Coordinator Lead")
  has(screen(board), "block:lead")
  close_child()
  for _, record in ipairs({ project, lane, task }) do
    board.focus:select_id(record.id)
    has(key(board, board:binding("\23")), "Unwatch")
    has(screen(board), "Watching")
    check(record.watching and board.focus:current() == record)
    key(board, board:binding("[119;5u"))
    check(not record.watching)
  end
  task.priority = -2
  has(open_child(), "Priority -2")
  has(key(board, "watch"):match("^[^\n]+"), "Watching")
  has(key(board, "watch"), "⌃W Watch")
  has(show_tab("scopes"), "No file scopes declared")
  centered("No file scopes declared", 100, 28)
  centered("No file scopes declared", 42, 12)
  local compact_frame = board:frame(100, 6)
  has(compact_frame[2], "File")
  check(board.body[1].height == 1, "Preserve a content row in shallow panes")
  check_sizes()
  for i = 1, 26 do feeds.scopes[i] = { id = i, task = task.id, repo = "dotfiles", path = "lib/file-" .. i } end
  revision = revision + 1
  has(tick(), "lib/file-1")
  has(open_child(6), "File scope #1")
  check(request.cursor == nil and request.id == task.id and request.limit == 1)
  close_child()
  has(key(board, "next"), "lib/file-26")
  has(open_child(), "lib/file-26")
  check(request.cursor == 25 and request.id == task.id)
  has(close_child(), "p2")
  key(board, "prev")
  has(show_tab("conflicts"), "No overlapping claims")
  centered("No overlapping claims", 80, 22)
  feeds.conflicts[1] = { id = 99, task = 6, project = 1, lane = 3, title = "Update shared config",
    path = "lib", repo = "dotfiles", owner_agent = "Builder", owner_block = "block:builder", status = "in progress" }
  local holder = item(6, "task", "Update shared config", "Update config", lane.id, 0, "in progress")
  by_id[holder.id] = holder
  revision = revision + 1
  has(tick(), "Builder")
  has(screen(board), "#6 Update shared config")
  check_sizes()
  has(open_child(nil, holder.id), "Update shared config")
  close_child()
  has(show_tab("artifacts"), "No artifacts attached")
  centered("No artifacts attached", 80, 22)
  feeds.artifacts = {
    { id = 2, item = task.id, kind = "report", title = "Test report", location = "file:///tmp/a report; echo hi",
      agent = "Builder", block_id = "block:builder", description = "Two focused checks passed." },
    { id = 8, item = task.id, kind = "link", title = "Build log", location = "build/log", agent = "CI",
      block_id = "block:ci", description = "" },
  }
  revision = revision + 1
  has(tick(), "Test report")
  check_sizes()
  has(key(board, "text", "report"), "1/1")
  has(open_child(), feeds.artifacts[1].location)
  has(screen(board), "Two focused checks passed.")
  has(screen(board), "block:builder")
  check_sizes()
  table.remove(feeds.artifacts, 1)
  revision = revision + 1
  has(tick(), "Artifact no longer attached")
  check(not screen(board):find("Build log", 1, true), "Never substitute a different attachment after removal")
  close_child()
  has(tick(), "No matches")
  centered("No matches", 80, 22)
  key(board, "clear")
  show_tab("dependencies")
  centered("No dependencies", 80, 22)
  close_child()

  has(show_tab("ready"), "No tasks ready to claim")
  centered("No tasks ready to claim", 80, 22)
  local urgent = item(7, "task", "Fix layout", "Prioritize the narrow view", lane.id, 0, "todo")
  local later = item(8, "task", "Polish labels", "Revise labels", lane.id, 0, "todo")
  urgent.project, urgent.lane, urgent.priority = project.id, lane.id, 5
  later.project, later.lane, later.priority = project.id, lane.id, -2
  by_id[urgent.id], by_id[later.id], feeds.ready = urgent, later, { urgent, later }
  revision = revision + 1
  has(tick(), "Priority")
  check(board.focus:current() == urgent)
  has(screen(board), "#1 / #3")
  check_sizes()
  has(open_child(), "Priority 5")
  close_child()

  has(show_tab("inbox"), "No unread updates")
  check_sizes()
  for id = 10, 36 do
    feeds.inbox[#feeds.inbox + 1] = { id = id, item = task.id, kind = "task", action = "update " .. id,
      agent = "Builder", block_id = "block:builder", at = event.at, changes = {} }
  end
  feeds.inbox[2] = { id = 11, item = comment.id, kind = "comment", parent = task.id, action = "created",
    agent = "Builder", block_id = "block:builder", at = event.at, changes = { description = { after = "Please check the labels" } } }
  watch_revision = watch_revision + 1 -- Same public revision, new deliveries from this block's watches.
  has(tick(), "update 10")
  has(screen(board, 120, 28), "Comment on #4 · Please check the labels")
  check(request.since == revision and request.since_watch == watch_revision - 1)
  check(not board:on_tick(os.time() + 3), "Skip an unchanged public and private revision")
  check_sizes()
  check(board.focus:current().id == 10)
  key(board, board:binding("\20"))
  check(not board.focus.sorted, "History sorting must not leak into oldest-first Inbox")
  has(open_child(4), "update 10")
  close_child()
  has(open_child(nil, task.id, board:binding("[13;5u")), "Check the small pane")
  close_child()
  has(key(board, "next"), "update 35")
  has(key(board, "text", "update 35"), "1/1")
  has(key(board, board:binding("\11")), "earlier pages")
  key(board, "quit")
  check(acknowledged == 0 and board.focus:current().id == 35, "Browsing or cancelling never acknowledges updates")
  key(board, board:binding("[107;5u"))
  key(board, "tab")
  key(board, "open")
  check(acknowledged == 35, "Acknowledge only through the confirmed event, even with a filtered page")
  has(key(board, "clear"), "update 36")
  check(not screen(board):find("p2", 1, true))
  acknowledged, watch_revision = 36, watch_revision + 1 -- Another viewer for the same block caught up.
  has(tick(), "No unread updates")
end
print("Passed " .. checks .. " plugin checks")
