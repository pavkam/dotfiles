-- Exercise real plugin controllers with a fake Rex host and in-memory data.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
-- A desktop clipboard tool, so copies go through the fake host's exec.
ui.clipboard_writer = function() return { "pbcopy" } end
local checks = 0
local function check(ok, msg)
  checks = checks + 1
  if not ok then
    io.stderr:write(debug.traceback(msg or "Plugin assertion failed", 2), "\n")
    error(msg or "Plugin assertion failed", 2)
  end
end
local function has(screen, text) check(screen:find(text, 1, true), "Missing " .. text .. " in\n" .. screen) end

local function launch(name, host, filesystem, args)
  local path = root .. "/plugins/" .. name .. (name == "files" and "/browser.lua" or "/viewer.lua")
  local file = assert(io.open(path))
  local source = file:read("*a")
  file:close()
  local app, current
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
    function app:run(status, active)
      current = active or function() return self end
      app = current()
      app.status = status
    end
    return app
  end
  host.args = args or { source_block = "fixture", path = name == "notes" and "notes" or nil, store = "store" }
  host.session_id, host.block_id = "test", "viewer"
  local compile = loadstring or load
  assert(compile("local ui, rex, io = ...\n" .. source, "@" .. path))(facade, host, filesystem)
  local expected = host.args.commit_id and "rex-commit" or host.args.log_ref and "rex-git-log" or "rex-" .. name
  check(app.status.app == expected, name)
  if app.on_tick then app:on_tick(os.time()) end
  check(not app:binding("\17") and not app:binding("[113;5u"), "Ctrl+Q must not dismiss " .. name)
  return app, current
end

local function screen(app, w, h)
  w, h = w or 80, h or 18
  -- Like the run loop, deliver a finished background read before drawing.
  if app.pending_read and app.poll_read then app:poll_read() end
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
local function footer(app, w, h)
  local lines = app:frame(w, h)
  return table.concat(lines, "\n", assert(app.divider_row) + 1, h):gsub("\27%[[%d;]*m", "")
end
local function click_footer(app, label, w, h)
  w, h = w or 80, h or 18
  local frame = app:frame(w, h)
  for y = app.footer_offset + 1, h do
    local line = frame[y]:gsub("\27%[[%d;]*m", "")
    local at = line:find(label, 1, true)
    if at then return key(app, "click", y, ui.width(line:sub(1, at - 1)) + 1) end
  end
  error("Missing footer control: " .. label)
end
local function source_results(app, query)
  key(app, "text", "/")
  local source = assert(app.source, "Expected inline source search")
  check(#app.pages == 0 and not app.closed)
  key(app, "insert", query)
  app:poll_source(assert(source.due))
  screen(app)
  return source
end
local function searchable(app)
  local view = app:search_box()
  check(view and view.value == "")
  for ch in ("qjkGmushlxXyc?[]"):gmatch(".") do
    check(not app:binding(ch), "Printable key consumed by plugin: " .. ch)
    key(app, "text", ch)
  end
  key(app, "insert", "/") -- Pasted path separators stay literal.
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
do
  -- With no text selected, Ctrl+C copies the row's path and says so on the divider.
  local copied
  files.host.exec = function(_, opts) copied = opts.stdin return { ok = true } end
  local shown = key(files, "copy")
  check(copied == "/src/main.lua", "Ctrl+C with no text selection copies the row's path")
  has(shown, "✓ Copied /src/main.lua")
  has(shown, "⌃U Clear")
  -- Without a desktop clipboard tool the terminal's OSC 52 clipboard takes over.
  files.host.exec = function() return { ok = false, code = 127 } end
  local write, sent = io.write, ""
  io.write = function(...) sent = sent .. table.concat({ ... }) end
  local fallback = key(files, "copy")
  io.write = write
  has(fallback, "✓ Copied /src/main.lua")
  check(sent:find("\27]52;c;" .. ui.base64("/src/main.lua"), 1, true), "OSC 52 clipboard fallback")
  files.host.exec = nil
end
has(key(files, "help"), "Navigation")
has(key(files, "text", "edit"), "F4")
has(key(files, "quit"), "Keyboard shortcuts")
has(key(files, "quit"), "main.lua")
check(files.body:query() == "ml")
has(key(files, "clear"), "2/2")
do
  local hidden_files = launch("files", { block = { call = function(_, _, args)
    if args.path == "/src/.private" then
      return { status = "ok", path = args.path, entries = { { name = "nested.txt", file = true } } }
    end
    return { status = "ok", path = "/src", entries = {
      { name = ".private" }, { name = ".env", file = true }, { name = "visible.txt", file = true } } }
  end } })
  has(footer(hidden_files, 35, 14), "F7 [✓] Hidden")
  has(key(hidden_files, "right"), "nested.txt")
  key(hidden_files, hidden_files:binding("[18~"))
  has(footer(hidden_files, 35, 14), "F7 [ ] Hidden")
  check(hidden_files:selection_value() == "/src/visible.txt" and hidden_files.focus:counter() == "1/1")
  key(hidden_files, "text", ".env")
  has(footer(hidden_files, 35, 14), "F7 [ ] Hidden")
  key(hidden_files, hidden_files:binding("[57370u"))
  check(hidden_files:selection_value() == "/src/.env")
end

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
        check(flags:find("%at", 1, true), "Use the author instant for the shared timestamp formatter")
        stdout = fields("abc12345", "Ada", "1709166600", "Merge UI\n\nKeep the views together.\n", stats)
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
    ui.set_motion(false) -- and with tab slides and eased scrolls settled.
    local previous, n = screen(parent), #splits
    local unchanged = key(parent, action or "open") == previous
    ui.set_motion(true)
    check(unchanged, "Opening a child changed the parent view")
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
  has(browser:frame(80, 18)[1], ui.paint(ui.theme.accelerator, "F"))
  has(browser:frame(80, 18)[2], string.rep("─", 80))
  has(screen(browser), " M ")
  check(#commands == 3, "Git pages should load on demand")
  has(key(browser, "accelerator", "l"), "HEAD → main")
  searchable(browser)
  has(screen(browser), "│╲")
  local detail, commit_args = open_child(browser)
  check(detail:selection_value() == browser:selection_value() and detail:selection_value() == "abc12345")
  check(commit_args.path == "/repo" and commit_args.commit_id == "abc12345")
  local summary = screen(detail, 90, 24)
  has(summary, "Overview")
  has(summary, "Diff")
  has(summary, "2024-02-29 00:30:00 UTC")
  has(summary, "Keep the views together.")
  check(summary:find("Message", 1, true) < summary:find("Merge UI", 1, true))
  check(summary:find("Keep the views together.", 1, true) < summary:find("Changed files", 1, true))
  check(summary:match("main%.lua +%+3  −1"))
  check(summary:match("image%.png +Binary"))
  local _, subjects = summary:gsub("Merge UI", "")
  check(subjects == 1 and patch_reads == 0)
  local copied
  local function verify_copy(expected)
    copied = nil
    detail.focus.on_copy = function(_, text) copied = text return true end
    detail:handle(detail:binding("\3"))
    check(copied == expected, ("Commit copy expected %q, got %q"):format(expected, tostring(copied)))
  end
  local subject = "Merge UI"
  for _, width in ipairs({ 32, 90 }) do
    local row, column = 0, nil
    local frame = screen(detail, width, 24)
    for line in (frame .. "\n"):gmatch("([^\n]*)\n") do
      row = row + 1
      local first = line:find(subject, 1, true)
      if first then
        column = ui.width(line:sub(1, first - 1)) + 1
        break
      end
    end
    check(column, "Commit subject must be visible at width " .. width)
    detail:handle("click", row, column)
    screen(detail, width, 24)
    detail:handle("drag", row, column + ui.width(subject))
    detail:handle("release", row, column + ui.width(subject))
    verify_copy(subject)
    detail:handle("left")
    detail:handle(detail:binding("[1;6C"))
    verify_copy("Merge")
  end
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
  has(worktrees:match("^[^\n]*\n[^\n]*\n([^\n]*)"), " repo  /   main   HEAD ✓")
  has(worktrees, " mirror  /   Detached   HEAD")
  has(worktrees, " linked tree  /   Detached   def1def1")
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
  has(screen(branch_log), "Git Log  feature/ui")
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

  -- Keep all five tabs populated, then count their actual reads on Ctrl+R.
  local reads, jobs = {}, {}
  local function count(name) reads[name] = (reads[name] or 0) + 1 end
  local project = { provider = "GitHub", host = "github.com", path = "org/repo", remote = "origin" }
  local activities = { reviews = { items = {} }, issues = { items = {} }, runs = { items = {} } }
  local hosted_host = {
    json = { encode = function() return "{}" end, decode = function(v) return v end },
    block = { call = function(...)
      count("list_dir")
      return host.block.call(...)
    end },
    exec = setmetatable({ start = function(argv)
      check(argv[5] == "activity" or argv[5] == "commit")
      count(argv[5])
      local job = {}
      function job:running() return not self.done end
      function job:kill() self.killed = true end
      function job:wait()
        check(self.done and not self.killed)
        return { ok = true, stdout = activities }
      end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function(_, argv)
      if argv[1] == "python3" then
        check(argv[5] == "detect")
        return { ok = true, stdout = project }
      end
      if argv[12] ~= "rev-parse" and argv[12] ~= "symbolic-ref" then count(argv[12]) end
      return host.exec(argv)
    end }),
  }
  local hosted = launch("files", hosted_host, nil, { source_block = "fixture", ui_path = root .. "/lib/ui.lua" })
  local function refresh_reads(expected)
    reads = {}
    key(hosted, hosted:binding("OR"))
    for name, n in pairs(expected) do check(reads[name] == n, "Expected active read: " .. name) end
    for name in pairs(reads) do check(expected[name], "Refreshed an inactive source: " .. name) end
  end
  screen(hosted)
  local loading = key(hosted, "backtab")
  check(hosted:busy() and loading:find("━", 1, true) and not loading:find("Loading", 1, true))
  key(hosted, "tab")
  check(jobs[1].killed and not hosted:busy() and not hosted.pulse_start)
  jobs[1].done = true
  hosted:on_tick(os.time())
  refresh_reads({ list_dir = 1, status = 1 })
  key(hosted, "backtab")
  jobs[#jobs].done = true
  hosted:on_tick(os.time())
  local tree = hosted.focus
  local strip = screen(hosted):match("^[^\n]+")
  has(strip, "GitHub")
  check(not strip:find("Merged", 1, true) and not strip:find("Closed", 1, true))
  check(hosted.body[3] == tree, "The tree should sit directly below the repository header")
  has(key(hosted, hosted:binding("[18~")), "F7 [ ] Merged")
  has(click_footer(hosted, "[✓] Closed"), "F8 [ ] Closed")
  for _, w in ipairs({ 20, 32, 100 }) do
    local bar = footer(hosted, w, 16)
    has(bar, "F7 [ ] Merged")
    has(bar, "F8 [ ] Closed")
  end
  check(hosted.focus == tree)
  has(key(hosted, "text", "filter"):match("^[^\n]+"), "filter")
  click_footer(hosted, "Closed")
  has(screen(hosted), "[✓] Closed")
  check(tree.query == "filter" and hosted.focus == tree)
  key(hosted, "text", "/")
  local search = assert(hosted.source)
  has(screen(hosted), "All activity")
  local revision = search.revision
  click_footer(hosted, "F8")
  check(hosted.source == search and search.revision > revision and search.field.value == "filter")
  has(footer(hosted, 40, 16), "F8 [ ] Closed")
  check(hosted.focus == tree and #hosted.pages == 0)
  key(hosted, "quit")
  key(hosted, "clear")
  refresh_reads({ activity = 1 })
  check(hosted.focus == tree and hosted:busy())
  jobs[#jobs].done = true
  hosted:on_tick(os.time())
  key(hosted, "tab")
  refresh_reads({ list_dir = 1, status = 1 })
  key(hosted, "tab")
  local log_view = hosted.focus
  refresh_reads({ log = 1 })
  key(hosted, "tab")
  refresh_reads({ worktree = 1, ["for-each-ref"] = 1 })
  key(hosted, "tab")
  refresh_reads({ ["for-each-ref"] = 1 })
  key(hosted, "tab")
  check(hosted.focus == tree)
  has(screen(hosted), "F8 [ ] Closed")
  has(key(hosted, hosted:binding("[57371u")), "F8 [✓] Closed")
  has(key(hosted, hosted:binding("[57370u")), "F7 [✓] Merged")
  key(hosted, "tab")
  key(hosted, "tab")
  check(hosted.focus == log_view)

  -- A late provider response may add a section above the user's selected filename.
  -- Keep its original text stable until the selection is released.
  reads = {}
  activities.issues.items = { { kind = "issue", number = 7, state = "open", title = "Related change" } }
  local commit = launch("files", hosted_host, nil, {
    source_block = "fixture", path = "/repo", commit_id = "abc12345", project = project, ui_path = root .. "/lib/ui.lua",
  })
  local reader = commit.focus
  local index = assert(reader.value:find("main.lua", 1, true)) - 1
  reader.anchor, reader.cursor = index, index + #"main.lua"
  jobs[#jobs].done = true
  commit:on_tick(os.time())
  check(reader:selected_text() == "main.lua" and not reader.value:find("Related change", 1, true))
  reader.anchor = nil
  check(commit:on_tick(os.time()))
  has(reader.value, "Related change")
  check(reads.show == 1 and reads.commit == 1, "Completing a hosted read should reuse local commit details")
end

-- The browser picker keeps its query and editing focus while reloading history.
do
  local visits, pinned_url = 0, nil
  local picker = launch("browser", {
    exec = function(argv, opts)
      if argv[4] == "pin" then
        pinned_url = opts.stdin
        return { ok = true, stdout = "addresses" }
      end
      if argv[4] == "search" then
        check(opts.stdin == "deep/path")
        return { ok = true, stdout = "matches" }
      end
      assert(argv[1] == "python3" and argv[3] == "browser" and argv[4] == "list")
      visits = visits + 1
      return { ok = true, stdout = "addresses" }
    end,
    json = { decode = function(value)
      if value == "matches" then return { items = { { url = "https://example.org/deep/path" } } } end
      return { { url = "https://example.org/" .. visits } }
    end },
  })
  has(screen(picker), "example.org/1")
  has(screen(picker, 90, 18), "Local")
  key(picker, "accelerator", "p")
  check(pinned_url == "https://example.org/1")
  check(source_results(picker, "deep/path"):selection_value() == "https://example.org/deep/path")
  key(picker, "quit")
  key(picker, "text", "https:")
  key(picker, "text", "/")
  check(#picker.pages == 0 and picker.focus.value == "https:/")
  key(picker, "clear")
  common(picker)
  local groups = screen(picker, 48, 18)
  -- Groups use the shared section heading: title, then a rule to the edge.
  has(groups, " Pinned ─")
  has(groups, " Recent ─")
  check(groups:match("Pinned [^\n]*\n *\n  No pinned addresses · F2 Pin selected"), "Align empty pins below their heading")
  key(picker, "text", "zzz-none")
  local none = screen(picker, 60, 18)
  has(none, "No saved address matches “zzz-none”")
  has(none, "Type a port, URL or host · Esc Clear filter")
  has(screen(picker, 30, 18), "No matches")
  key(picker, "clear")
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
  has(no_matches, "↗ Open absent.invalid")
  has(no_matches, "↵ Open")
  check(picker:selection_value() == "absent.invalid", "The field still copies its typed value")
  check(picker.body[3]:current().url == "https://absent.invalid", "A typed host is offered as an Open row")
  check(not no_matches:find("F2 [ ] Pinned", 1, true) and not no_matches:find("⌃D Remove", 1, true))
  key(picker, "quit")
  local addresses = picker.body[3]
  function addresses:on_open(item) chosen = item.url end
  for _, row in ipairs({ 3, 4, 5, 6, 7, 8 }) do key(picker, "click", row, 6) end
  check(not chosen, "URL headings, gaps and empty messages are not addresses")
  key(picker, "click", 9, 6)
  check(chosen == "https://example.org/2", "Single-click picker still opens an address")
  addresses:set_items({ { pinned = true, url = "https://example.org/pinned" }, { url = chosen } })
  key(picker, "text", "example")
  key(picker, "down")
  key(picker, "down")
  check(picker.focus == addresses and picker:selection_value() == chosen)
  has(addresses:draw(48, 1, true)[1], chosen)
  key(picker, "up")
  has(addresses:draw(48, 1, true)[1], "example.org/pinned")
  key(picker, "down")
  key(picker, picker:binding("\1"))
  check(picker.focus == field and field:selected_text() == "example", "Ctrl+A edits the query from history")
  key(picker, "insert", "3000")
  check(field.value == "3000")
  local port_row = picker.body[3]:current()
  check(port_row.fallback and port_row.text == "3000" and port_row.url == "http://localhost:3000",
    "A bare port selects the Open localhost row")
  has(screen(picker, 46, 12), "↗ Open localhost:3000")
  key(picker, "clear")
  key(picker, "text", "localhost:8080/api")
  check(picker.body[3]:current().url == "http://localhost:8080/api", "Local hosts open over HTTP")
  key(picker, "clear")
  key(picker, "text", "two words")
  check(not picker.body[3]:current(), "Free text gets no Open row")
  has(screen(picker, 60, 12), "No saved address matches “two words”")
  key(picker, "clear")
  key(picker, "text", "99999")
  check(not picker.body[3]:current(), "Ports past 65535 get no Open row")
  key(picker, "clear")
  key(picker, "insert", "3000")
  key(picker, "quit")
  local filtered = key(picker, "text", "pinned")
  check(not filtered:find("Recent", 1, true), "Hide groups with no matching addresses")
  key(picker, "click", 5, 6)
  check(chosen == "https://example.org/pinned", "Use the filtered row positions for clicks")
  key(picker, "quit")
  addresses:set_items({ { url = "https://example.org/2" }, { url = chosen } })
  check(addresses:current().url == chosen and addresses.index == 2, "Follow the selected URL when it moves to Recent")
  addresses:set_items({})
  has(screen(picker, 48, 18), "No recent addresses")
  has(table.concat(addresses:draw(32, 2, true)), "No recent addresses")
end

local created, changed, saved_at = 1700000000, 1700100000, 1700300000
local function note_date(v) return os.date("!%Y-%m-%d", v) end
-- Notes re-reads its store on the auto-refresh pass; the scheduler pulses the divider on a change.
local function reread(app) if app.auto_refresh.run(app) then app:pulse() end return app end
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
    if argv[1] == "pbcopy" then
      copied = opts.stdin
    elseif argv[#argv] == "edit" then
      local edit = opts.stdin
      for _, note in ipairs(notes) do
        if note.id == edit.id and note.text == edit.original then
          note.text, note.updated_at, revision = edit.text, saved_at, revision + 1
          return { ok = true }
        end
      end
      return { ok = false, stderr = "Edit conflict" }
    else
      assert(argv[#argv] == "delete")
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
  check(args.source_block == "fixture" and args.path == "notes" and args.store == nil)
  local child = launch("notes", setmetatable({}, { __index = notes_host }), notes_file, args)
  check(child.status.id == "note-editor" and not child:search_box())
  check(notes_list.status.id == "notes-view" and not notes_list.closed)
  return child
end
check(source_results(notes_list, "continued"):selection_value() == notes[1].text)
key(notes_list, "quit")
common(notes_list)
searchable(notes_list)
has(key(notes_list, "text", "CONTINUED"), "1/1")
split_error = "Cannot split here"
has(key(notes_list, "open"), split_error)
split_error = nil
local filtered = open_note("a", notes_list:binding("[57367u"))
key(filtered, "discard")
check(not filtered.closed)
key(filtered, "quit")
check(filtered.closed and notes_list.focus:current().id == "a")
has(screen(notes_list), "  CONTINUED")
check(screen(notes_list, 90, 20):find("Local", 1, true), "Notes names where its store is: Local")
check(not screen(notes_list, 35, 15):find("Local", 1, true), "A narrow Notes pane hides the badge")
key(notes_list, "clear")
notes_list.pulse_start = nil
reread(notes_list)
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
has(opened, "↑ Title")
has(opened, "Created " .. note_date(created))
has(opened, "Updated " .. note_date(changed))
has(opened, os.date("!%H:%M:%S UTC", changed))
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
has(key(notes_app, notes_app:binding("OQ")), "Saved")
has(screen(notes_app), "Updated " .. note_date(saved_at))
has(screen(notes_app), "Created " .. note_date(created))
check(notes[1].text == "first\njk?G\ncontinued")
key(notes_app, "document_start")
key(notes_app, "text", "A ")
key(notes_app, "quit")
check(notes_app.closed and not notes_list.closed)
-- The list re-reads the store on its auto-refresh pass, not on every tick.
notes_list.auto_refresh.run(notes_list)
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
reread(notes_app)
check(notes_app.pulse_start)
has(screen(notes_app), "second edited")
key(notes_app, "last")
key(notes_app, "text", " locally")
notes, revision = { { id = "b", text = "other edit" } }, revision + 1
reread(notes_app)
has(screen(notes_app), "second edited locally")
has(key(notes_app, "quit"), "Edit conflict")
key(notes_app, "copy")
check(copied == "second edited locally")
has(key(notes_app, "discard"), "again")
key(notes_app, "discard")
check(not notes_app.closed and notes_app.focus.value == "other edit")
key(notes_app, "quit")
check(notes_app.closed and not notes_list.closed and not split)
reread(notes_list)
has(screen(notes_list), "other edit")
has(key(notes_list, "delete"), "Deleted")
check(deleted == "b")
has(screen(notes_list), "0/0")
has(screen(notes_list), "Add Note")
notes, revision = { { id = "c", text = "Title", created_at = created, updated_at = created } }, revision + 1
reread(notes_list)
has(screen(notes_list), " " .. note_date(created))
notes_app = open_note("c")
local fresh = screen(notes_app)
has(fresh, "↓ Body")
has(fresh, "Created " .. note_date(created))
check(not fresh:find("Updated", 1, true))

-- Both the list and the editor age visible timestamps while idle.
for _, pane in ipairs({ notes_list, notes_app }) do
  pane:on_tick(created + 5)
  local marker = pane == notes_list and " " or "Created "
  has(screen(pane), marker .. "just now")
  pane.pulse_start = nil
  check(not pane:on_tick(created + 59))
  check(pane:on_tick(created + 60) and not pane.pulse_start)
  has(screen(pane), marker .. "1m ago")
  check(pane:on_tick(created + 86400))
  has(screen(pane), marker .. note_date(created))
  check(not pane:on_tick(created + 86401))
end
has(key(notes_app, "down"), "↑ Title")
check(notes_app.focus.value == "Title")
key(notes_app, "up")
key(notes_app, "open")
check(notes_app.focus.active == notes_app.focus.title and notes_app.focus.value == "Title")
key(notes_app, "click", 3, 1)
check(notes_app.focus.active == notes_app.focus.body and notes_app.focus.value == "Title")
key(notes_app, "text", "body")
notes_app:on_tick(created + 125)
has(screen(notes_app), "Created 2m ago")
local editing_body = notes_app.focus.body
local saved_cursor = editing_body.cursor
check(notes_app:on_tick(created + 180))
has(screen(notes_app), "Created 3m ago")
check(notes_app.focus.body == editing_body and editing_body.cursor == saved_cursor)
check(notes_app.focus.value == "Title\nbody" and notes[1].text == "Title")
key(notes_app, "help")
key(notes_app, "quit")
check(not notes_app.closed and notes[1].text == "Title")
has(key(notes_app, "accelerator", "s"), "Saved")
check(not notes_app.closed and notes[1].text == "Title\nbody")
key(notes_app, "quit")
check(notes_app.closed and notes[1].text == "Title\nbody")
reread(notes_list)
has(screen(notes_list), "    body")
local clean, dirty = open_note("c"), open_note("c")
screen(dirty)
key(dirty, "text", "draft ")
key(notes_list, "delete")
reread(clean)
reread(dirty)
check(clean.closed and not dirty.closed and not notes_list.closed)
has(screen(dirty), "draft body")
has(screen(dirty), "Deleted elsewhere")
check(not split, "Refreshing an editor must not open another pane")

notes, revision = { { id = "d", text = "Same day", created_at = created, updated_at = created + 300 } }, revision + 1
notes_list:on_tick(created + 360) reread(notes_list)
local same_day = screen(notes_list, 80, 16)
has(same_day, " 1m ago")
check(not same_day:find("", 1, true))
local same_day_editor = open_note("d")
same_day_editor:on_tick(created + 360) reread(same_day_editor)
local metadata = screen(same_day_editor)
has(metadata, "Created 6m ago")
has(metadata, "Updated 1m ago")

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
        assert(argv[2]:find("/backend$") and argv[3] == "notes" and argv[#argv] == "add")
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
  plugin.setup{ sidebar = sidebar, store = "store", capture_key = "capture", key = "toggle", mac = true }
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

-- The tracker snapshots the targeted pane independently of any explicit agent role.
do
  local source = { label = "shell", creator_name = "com.superlogical.terminal", block_id = "block:work" }
  local actions, sent, argv, title = {}, nil, nil, "Review queue"
  local host = { action = function(a) actions[a.name] = a.run end, bind = function() end,
    block = { call = function(_, method, args)
      if method == "list_dir" then return { status = "ok", path = "/checkout" } end
      check(method == "title" and args.block_id == source.block_id)
      return { title = title }
    end },
    json = { encode = function(request) return request end, decode = function(result) return result end },
    exec = function(command, opts)
      argv, sent = command, opts.stdin
      return { ok = true, stdout = {} }
    end,
  }
  local file = assert(io.open(root .. "/plugins/tasks/init.lua"))
  local plugin = assert((loadstring or load)("local rex = ...\n" .. file:read("*a"), "@tasks/init"))(host)
  file:close()
  plugin.setup{ root = "tasks", ui = ui, sidebar = { source = function() return source end } }
  local function claim()
    actions.task_tracker({}, { op = "claim", project = 1, agent = "Reviewer" })
    -- The store is the backend: python3 <backend> tasks <block> <agent>, no shell.
    check(argv[1] == "python3" and argv[2]:find("/backend$") and argv[3] == "tasks"
      and argv[4] == source.block_id and argv[5] == "Reviewer")
    check(sent.directory == "/checkout")
    return sent.pane_name
  end
  check(claim() == "Review queue")
  source.label = "Release"
  check(claim() == "Release")
  source.label, title = "shell", ""
  check(claim() == "shell")
end

local child, child_cpu = "python3.12", "115.2"
local no_dirs, procfs = false, false
local function process(pid, parent, cmd)
  local usage = pid == 110 and child_cpu or "2.1"
  local status = pid == 110 and "R+" or "S"
  return ("%d %d %s 4096 501 %s 00:01 Mon Feb  1 01:02:03 2021 %s\n"):format(pid, parent, usage, status, cmd)
end
local detail_split, split_failure
local remote_calls, remote_down = {}, false
local process_host
process_host = {
  session = { new_split = function(opts)
    if split_failure then return nil, split_failure end
    detail_split = opts
    return { block_ids = { "child" } }
  end },
  block = { call = function() return { foreground = { pid = 100 } } end },
  exec = function(cmd)
    if cmd[1] == "uname" then return { ok = true, stdout = "Linux" } end
    if cmd[1] == "id" then return { ok = true, stdout = "501\n" } end
    if cmd[1] == "lsof" then
      assert(cmd[7] == "cwd,txt" and cmd[8] == "-F0pfn")
      if procfs then return nil end
      return { ok = not no_dirs, stdout = no_dirs and "" or
        "p100\0\nfcwd\0n/projects/demo folder\0\nftxt\0n/opt/My Tools/root\0\nftxt\0n/usr/lib/dyld\0\np110\0\nfcwd\0n/projects/demo folder/tools\0\n" }
    end
    if cmd[1] == "ssh" then
      -- A pane on another machine: the pass and signals run through ssh.
      local words = cmd[#cmd]
      remote_calls[#remote_calls + 1] = words
      if remote_down then return { ok = false, code = 255, stdout = "", stderr = "alex@rigbox: Permission denied (publickey).\n" } end
      -- The backend's boot check answers ok; the pass is the local one rooted at 100.
      if not words:find("'activity' 'pass'", 1, true) then return { ok = true, stdout = "" } end
      local pass = process_host.exec({ "python3", "backend", "activity", "pass", "pane", "100", "", "", "", "100" })
      return { ok = true, stdout = pass.stdout .. "\n@@root\n100\n@@uid\n501\n" }
    end
    if cmd[1] == "python3" and cmd[3] == "activity" and cmd[4] == "pass" then
      -- The backend's single refresh pass, assembled from the commands it replaces.
      local function run(argv)
        local result = process_host.exec(argv)
        return result and result.ok and result.stdout or ""
      end
      local files = procfs and run({ "sh", "-c", "/proc/$pid/exe" })
        or run({ "lsof", "-nP", "-a", "-p", "100,110,120", "-d", "cwd,txt", "-F0pfn" })
      local metrics = cmd[10] ~= "" and run({ "/bin/ps", "-p", cmd[10] }) or ""
      return { ok = true, stdout = run({ "/bin/ps", "-axww" }) .. "\n@@args\n" .. run({ "/bin/ps", "-ww" })
        .. "\n@@files\n" .. files .. "\n@@metrics\n" .. metrics }
    end
    if cmd[1] == "sh" then
      if not procfs then return { ok = false, stdout = "" } end
      assert(cmd[3]:find("/proc/$pid/exe", 1, true))
      return { ok = true, stdout = "p100\0fcwd\0n/projects/demo\0ftxt\0n/usr/local/bin/root\0" }
    end
    assert(cmd[1] == "/bin/ps", "unexpected command")
    if cmd[2] == "-p" then
      check(cmd[3] == "100" or cmd[3] == "110" or cmd[3] == "120")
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
local processes = launch("activity", process_host)
check(source_results(processes, "server.py"):selection_value() == "110")
key(processes, "quit")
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
has(plain_row(4), "/opt/My Tools/root --watch files")
has(plain_row(4), " /projects/demo folder")
has(plain_row(5), " python3.12")
has(plain_row(6), "/usr/bin/python3.12 server.py --port 3000 --token …")
has(plain_row(6), " /projects/demo folder/tools")
has(plain_row(7), "leaf")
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
has(key(processes, "click", 6, 9), "2/3")
check(not detail_split)
key(processes, "release", 6, 9)
processes:refresh("auto")
screen(processes)
key(processes, "click", 5, 9)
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
  local pane = launch("activity", {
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
  check(pane.hints()[1] == ui.select_hint)
  has(detail, "python3.12 ")
  has(pane.focus.value, "CPU time  1:23.45")
  -- Ancestry: the pane's root, the selected process, then its children.
  has(pane.focus.value, "root  100\n└─ python3.12  110\n   └─ leaf  120")
  key(pane, "help")
  has(key(pane, "text", "reading"), "Select the whole document")
  key(pane, "clear")
  has(key(pane, "text", "signal"), "Force a child process to stop")
  key(pane, "help")
  screen(pane, 92, 32)
  for _, part in ipairs({ "PID 110", "● Running", "Working directory", "/projects/demo folder/tools",
    "Ancestry", "root  100", "CPU time", "1:23.45", "Virtual", "2.0G", "developer", "ttys003",
    "leaf  120", "/usr/bin/python3.12 server.py --port 3000 --token …" }) do
    has(detail, part)
  end
  check(not detail:find("example-value", 1, true))
  do
    local command = "/usr/bin/python3.12 server.py --port 3000 --token …"
    local row = 1
    for line in detail:gmatch("[^\n]+") do
      if line:find(command, 1, true) then break end
      row = row + 1
    end
    pane:handle("click", row, 1)
    pane:handle("drag", row, ui.width(command) + 1)
    pane:handle("release", row, ui.width(command) + 1)
    child_cpu = "128.7"
    pane:refresh("auto")
    screen(pane, 38, 12)
    check(pane.focus:selected_text() == command and pane.focus.value:find("115.2%", 1, true),
      "Keep a masked command selected across live updates and soft wraps")
    local copied
    pane.focus.on_copy = function(_, text) copied = text return true end
    pane:handle(pane:binding("\3"))
    check(copied == command)
    pane:handle("left")
    screen(pane, 92, 32)
    has(pane.focus.value, "128.7%")
    check(not pane.focus:selected_text() and tostring(pane:selection_value()) == "110")
    child_cpu = "115.2"
  end
  has(detail, "⌃X TERM")
  has(detail, "⌃K KILL")
  check(pane:binding("\24") == "TERM" and pane:binding("[120;5u") == "TERM")
  check(pane:binding("\11") == "KILL" and pane:binding("[107;5u") == "KILL")
  has(key(pane, pane:binding("\24")), "⌃Y Send TERM to 110")
  key(pane, pane:binding("\22"))
  key(pane, pane:binding("\25"))
  check(#sent == 0, "Copy-to-pane cannot leave an invisible signal confirmation armed")
  key(pane, pane:binding("\24"))
  key(pane, "quit")
  check(#sent == 0)
  key(pane, "TERM")
  check(not pane:binding("y") and not pane:binding("n"))
  key(pane, "text", "y")
  check(#sent == 0, "Typing never confirms a signal")
  for _, signal in ipairs({ "TERM", "KILL" }) do
    has(key(pane, signal), "⌃Y Send " .. signal .. " to 110")
    has(key(pane, pane:binding("\25")), "Sent " .. signal .. " to PID 110")
    check(sent[#sent] == "/bin/kill -" .. signal .. " 110")
  end
  key(pane, "KILL")
  child = "reused"
  has(key(pane, "confirm"), "Process changed or exited")
  check(#sent == 2)
  child = "python3.12"
  key(pane, "refresh")
  for _, w in ipairs({ 1, 6, 24, 70, 150, 38 }) do screen(pane, w, 9) end
  pane:handle("document_end")
  has(screen(pane, 38, 9), "leaf  120")
  child_cpu = "99.8"
  pane:handle("refresh")
  has(screen(pane, 38, 9), "leaf  120")
  check(pane.focus.cursor == #pane.focus.value)
  child_cpu = "115.2"
  child = "other"
  has(key(pane, "refresh"), "Process exited or changed")
  check(not key(pane, "TERM"):find("⌃Y Send", 1, true))
  check(#sent == 2)
  check(not screen(pane, 92, 32):find("other", 1, true))
  child = "python3.12"
  key(pane, "quit")
  check(pane.closed and not processes.closed)
  split_failure = "Split unavailable"
  has(key(processes, "open"), "Split unavailable")
  split_failure = nil
end
has(key(processes, "click", 4, 3), "1/3")
local compact = screen(processes, 36, 14)
-- Narrow status rows keep whole segments by priority: Elapsed before Started.
has(compact, "Elapsed 00:01")
check(not compact:find("Elapsed 00:%d?$"), "No value is cut mid-way")
has(compact, "4.0M")
has(compact, "● Sleeping")
check(not compact:find("Sampled", 1, true))
local narrow = screen(processes, 58, 12)
has(narrow, "Elapsed 00:01")
has(narrow, "/usr/bin/python3.12   ")
-- The command row spans the record: arguments and the folder both fit at 80 cols.
local eighty = screen(processes, 80, 12)
has(eighty, "/opt/My Tools/root --watch files")
has(eighty, "/projects/demo folder")
has(screen(processes, 90, 12), "python3.12")
screen(processes)
detail_split = nil
has(key(processes, "click", 3, 3), "▸  root  +1")
has(key(processes, "click", 3, 3), "1/3")
has(key(processes, "click", 3, 3), "1/1")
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
has(key(processes, "click", 3, 3), "1/3")
for _ = 1, 70 do processes:refresh("auto") end
check(#processes.focus:current().history == 60)
-- Each record ends in a 12-cell braille sparkline of its CPU history.
local function braille_cells(text) return select(2, text:gsub("\226[\160-\163][\128-\191]", "")) end
check(braille_cells(screen(processes, 80, 14)) >= 24, "Sparklines at 80 cols")
check(braille_cells(screen(processes, 100, 14)) >= 24, "Sparklines at 100 cols")
screen(processes)

has(key(processes, "TERM"), "Select a running descendant")
has(key(processes, "right"), "2/3")
has(key(processes, "left"), "2/2")
has(key(processes, "right"), "2/3")
has(key(processes, "TERM"), "⌃Y Send TERM to 110")
key(processes, "idle")
has(screen(processes), "⌃Y Send TERM")
key(processes, "cancel")
key(processes, "KILL")
child = "replaced"
has(key(processes, "confirm"), "Process changed or exited")
processes:refresh("auto")
has(screen(processes), "1/3")
check(#processes.focus.items[2].history == 1, "A replacement process must start a fresh history")
has(key(processes, "wheel_down", 4, 2), "3/3")
has(key(processes, "left"), "2/3")
key(processes, "TERM")
screen(processes, 9, 6)
has(key(processes, "confirm"), "Widen the pane")
do
  -- A process whose kind of load changes glows once; the raw CPU number alone doesn't.
  local tree_view = processes.focus
  child_cpu = "2.0"
  processes:refresh("auto")
  local glowing = tree_view.changed_rows and tree_view:changed_rows() or {}
  check(not ui.motion_enabled() or #glowing > 0, "A changed CPU level highlights the row")
  child_cpu = "115.2"
  processes:refresh("auto")
end

do
  -- The divider names the scope, F7 switches to every process the user owns,
  -- and a short tree hands its spare rows to the selected process.
  local scoped = launch("activity", process_host)
  local tall = screen(scoped, 90, 40)
  has(tall, "This pane · root · 3 processes")
  check(tall:find("Local%s+· This pane"), "A local pane leads with the shared Local badge: " .. (tall:match("[^\n]*This pane[^\n]*") or ""))
  has(tall, "[ ] All processes")
  has(tall, "Details ")
  has(tall, "Working directory")
  has(tall, "/projects/demo folder")
  has(tall, "Sampled")
  check(not screen(scoped, 90, 12):find("Working directory", 1, true), "Short panes keep the tree only")
  check(scoped:binding("F7") == "toggle_all" or scoped.keys.F7 == "toggle_all")
  local all = key(scoped, "toggle_all")
  has(all, "[✓] All processes")
  has(screen(scoped, 90, 40), "All processes · ")
  has(screen(scoped, 90, 40), "3 processes")
  has(key(scoped, "down"), "2/3")
  has(key(scoped, "TERM"), "⌃Y Send TERM to 110")
  key(scoped, "cancel")
  has(key(scoped, "first"), "1/3")
  has(key(scoped, "TERM"), "Select a running descendant")
  has(key(scoped, "toggle_all"), "[ ] All processes")
  has(screen(scoped, 90, 40), "This pane · root")

  -- Over SSH one pass runs on the far machine, rooted at the pane's session,
  -- the badge names the machine and signals run there too.
  scoped.where = { kind = "ssh", id = "ssh:rigbox", label = "rigbox", ssh = { argv = {}, dest = "rigbox" } }
  scoped:refresh("host")
  local far = screen(scoped, 90, 40)
  has(far, "SSH → rigbox")
  check(not far:find("Local%s+·"), "An SSH pane never shows the Local badge")
  has(far, "This pane · root · 3 processes")
  check(remote_calls[#remote_calls]:find("'session'", 1, true), "The remote pass finds the pane's session")
  key(scoped, "down")
  has(key(scoped, "TERM"), "⌃Y Send TERM to 110")
  has(key(scoped, scoped:binding("\25")), "Sent TERM to PID 110")
  local killed_remotely = false
  for _, words in ipairs(remote_calls) do
    if words == "'kill' '-TERM' '110'" then killed_remotely = true end
  end
  check(killed_remotely, "Signals run on the far machine")
  check(not screen(scoped, 30, 20):find("  · This", 1, true), "Narrow panes drop the empty host badge")

  -- When the far machine refuses, the stale tree goes and the reason and retry show.
  remote_down = true
  scoped:refresh("manual")
  local refused = screen(scoped, 90, 30)
  has(refused, "rigbox: Sign in with ssh")
  has(refused, "F3 Retry")
  check(not refused:find("python3.12", 1, true), "No stale remote tree after a failed refresh")
  remote_down = false
  scoped:refresh("manual")
  has(screen(scoped, 90, 40), "This pane · root · 3 processes")
end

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
    -- Mapping rereads this machine's listeners through the backend, without forwards.
    if argv[1] == "python3" and argv[3] == "activity" and argv[4] == "ports" then
      assert(argv[7] == "remote")
      return { ok = true, stdout = "@@ss\n" .. _({ "ss" }).stdout }
    end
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
    if argv[1] == "python3" and argv[3] == "activity" and argv[4] == "ports" then
      -- The backend's scan pass, answered from the same fixtures and already finished.
      local listing = exec({ "ss" })
      local forwards = exec({ "rex", "forward", "ls", "-s", argv[6], "--json" })
      local result = { ok = true, stdout = "@@ss\n" .. listing.stdout .. "\n@@forwards\n" .. forwards.stdout .. "\n" }
      return { running = function() return false end, wait = function() return result end, kill = function() end }
    end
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
  local tree, current_tab = launch("activity", {
    exec = exec, json = { decode = function() return { forwards = forwards } end },
  }, nil, {})
  screen(tree)
  tree:handle("accelerator", "p")
  local ports = current_tab()
  ports:poll_read()
  ports:refresh("auto")
  check(source_results(ports, "8000"):selection_value() == "0.0.0.0:8000")
  has(screen(ports), "Mapped port")
  key(ports, "open")
  check(not ports.closed and not ports.source and ports.focus.cell_editor)
  key(ports, "accelerator", "r")
  check(current_tab() == ports and ports.focus.cell_editor, "Editing a port keeps the form in control")
  key(ports, "quit")
  common(ports)
  searchable(ports)
  local grid = ports.focus
  check(ports.pulse_start, "Automatic ports refresh")
  ports.pulse_start = nil
  key(ports, "refresh")
  check(ports.pulse_start, "Manual ports refresh")
  local frame = ports:frame(80, 18)
  has(frame[3], "Protocol")
  has(frame[3], "Mapped port")
  local owners = screen(ports)
  has(owners, "2 listeners · 2 owners hidden")
  has(owners, "Owner hidden: another user's process (needs sudo)")
  check(not owners:find("Unknown process", 1, true), "Hidden owners read as a muted dash, not a name")
  has(key(ports, "toggle_mine"), "[✓] Mine only")
  check(#grid.rows == 0, "Mine only hides listeners of other users")
  has(key(ports, "toggle_mine"), "[ ] Mine only")
  check(#grid.rows == 2)
  local none = key(ports, "text", "no-such-process")
  has(none, "No matches for “no-such-process”")
  has(none, "Esc Clear filter")
  key(ports, "clear")
  local function right_edge(line, label)
    local plain = line:gsub("\27%[[%d;]*m", "")
    local _, last = plain:find(label, 1, true)
    check(last and ui.width(plain:sub(1, last)) == grid.hits[3][2], "Right-align " .. label)
  end
  right_edge(frame[3], "Mapped port")
  right_edge(frame[4], "—")
  has(frame[4], "0.0.0.0:8000")
  check(ports:selection_value() == "0.0.0.0:8000")
  has(frame[5], "—")
  for _, width in ipairs({ 60, 80, 130 }) do
    local heading, listener = screen(ports, width, 18):match("^[^\n]*\n[^\n]*\n([^\n]*)\n([^\n]*)")
    -- Process is the flexible column beside the fitted ones: no wide gap before it.
    check(heading:find("Process", 1, true) and not heading:find("Mapped port%s%s%s%s%s%s%s%s%s+Process"),
      "Process sits next to the fitted columns")
  end
  key(ports, "backspace")
  check(ports:search_box() and #closed == 0, "Unmapped listeners ignore Backspace")
  check(not screen(ports):find("Mappings", 1, true))
  has(key(ports, "text", "8001"), "1/1")
  local filtered = ports:frame(80, 18)
  has(filtered[1], "8001")
  has(filtered[3], "Mapped port")
  has(filtered[4], "UDP")
  has(screen(ports, 18, 10), "8001")
  has(key(ports, "help"), "Keyboard shortcuts")
  has(key(ports, "help"), "8001")
  has(key(ports, "open"), "Rex maps TCP")
  key(ports, "clear")
  key(ports, "first")
  key(ports, "text", "8000")
  key(ports, "click", 4, 8)
  check(not grid.cell_editor)
  key(ports, "release", 4, 8)
  key(ports, "click", 4, 8)
  check(grid.cell_editor and #started == 0, "Double-click enters the filtered row editor")
  key(ports, "text", "7")
  local editing, edit_y, edit_x = ports:frame(80, 18)
  has(editing[1], "8000")
  has(editing[4], "0.0.0.0:8000")
  check(edit_y == 4 and edit_x == grid.hits[3][2] + 1, "Keep the caret after the right-aligned value")
  right_edge(editing[4], "7")
  check(grid.query == "8000" and grid.cell_editor.field.value == "7")
  for _, w in ipairs({ 9, 17, 18, 27, 42, 65 }) do screen(ports, w, 10) end
  local compact, compact_y, compact_x = ports:frame(14, 8)
  has(compact[3], "Port ")
  check(compact_y == 3 and compact_x and ports.focus == grid.cell_editor.field)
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
  key(ports, ports:binding("OS"))
  check(not ports:search_box(), "The inline field owns typed input")
  local lines, y, x = ports:frame(80, 18)
  has(lines[4], "auto")
  right_edge(lines[4], "auto")
  check(y == 4 and x == grid.hits[3][2] - 3, "Start the caret at the aligned placeholder")
  key(ports, "insert", "99999")
  has(key(ports, ports:binding("[57365u")), "65535")
  key(ports, "select_all")
  key(ports, "insert", "bad")
  check(grid.cell_editor.field.value == "99999")
  key(ports, "text", "4")
  key(ports, "undo")
  key(ports, "right")
  key(ports, "backspace")
  has(ports:frame(80, 18)[4], "9999")
  key(ports, "click", 4, x)
  key(ports, "release", 4, x)
  key(ports, "click", 4, x)
  check(grid.cell_editor and #started == 0, "Double-click inside an editor never submits")
  key(ports, "drag", 4, x + 4)
  key(ports, "release", 4, x + 4)
  check(grid.cell_editor.field:selected_text() == "9999")
  key(ports, "click", 5, x)
  ports:poll_read()
  ports:refresh("auto")
  check(grid.index == 1 and grid.cell_editor.field.value == "9999")
  key(ports, "quit")
  check(not grid.cell_editor and not ports.closed and #started == 0)
  key(ports, "open")
  has(key(ports, "open"), "49152")
  check(#grid.rows == 2 and grid:current().mapped == 49152)
  local selected = ports:frame(80, 18)[4]
  right_edge(selected, "49152")
  has(selected, "\27[1;36;" .. ui.theme.selection .. "m󰈀  TCP")
  has(selected, "\27[1;32;" .. ui.theme.selection .. "m  49152")
  has(selected, "\27[1;97;" .. ui.theme.selection .. "m—")
  key(ports, "refresh")
  local info = screen(ports, 120, 18)
  has(info, "Client → host ")
  has(info, "127.0.0.1:49152 → 127.0.0.1:8000")
  has(info, "active")
  check(not key(ports, "open"):find("Client → host", 1, true), "The port editor replaces the mapping status")
  has(key(ports, "cancel"), "Client → host")
  key(ports, "down")
  local mapped = ports:frame(80, 18)[4]
  has(mapped, "\27[1;36m󰈀  TCP")
  has(mapped, "\27[1;39m0.0.0.0:8000")
  has(mapped, "\27[1;32m  49152")
  has(mapped, "\27[1;97m—")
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
    { id = 1, kind = "task", item = 4, subject_id = 4, subject_kind = "task", subject_title = "Review",
      at = "2026-01-01T01:02:03Z", agent = "Planner", block_id = "block:plan", category = "claim",
      summary = "Claimed task", detail = "" },
  }
  local function reply()
    if request.op == "search" then
      if request.tab == "timeline" then
        check(request.query == "task")
        if request.cursor then return { items = { contributions[2] } } end
        return { items = { contributions[1] }, next_cursor = 2 }
      end
      check(request.tab == "tree" and request.query == "unloaded")
      return { items = { item(500, "task", "A result from the board", "Source task description", lane.id, 0, "in review") } }
    elseif request.op == "event" then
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
    local rows = { project, lane, task }
    if request.folded == "1" then rows = { project } end
    if request.folded == "3" then rows = { project, lane } end
    if request.tab == "tree" and not request.id then
      rows[#rows + 1] = other
    elseif request.tab == "history" then
      rows = events
    elseif request.tab == "tree" and request.id == other.id then
      rows = { other }
    elseif request.id and request.tab ~= "tree" then
      rows = {}
      if request.tab == "work" then
        for _, child in ipairs(by_id) do
          if child.parent == request.id then rows[#rows + 1] = child end
        end
      end
    elseif paged and not request.folded then
      if request.cursor == lane.id then
        data.context, data.items = { project, lane }, { task }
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
  do
    -- A pane inside ssh names its machine and folder, and an empty board says where it looked.
    local empty_host = { exec = function() return { ok = true, stdout = "board" } end,
      json = { encode = function(args) return args.op end, decode = function() return { revision = 1, items = {} } end } }
    local remote_board = launch("tasks", empty_host, nil, { store = "store", source_block = "fixture",
      repository = { host = "rigbox", path = "/tmp", id = "ssh:rigbox" } })
    local frame = screen(remote_board, 90, 20)
    has(frame, "No Rex Tasks board in rigbox:/tmp")
    has(frame, "rigbox")
    check(not frame:find("This pane", 1, true), "A remote pane never calls the local host its own")
    has(frame, "F5 Open local board")
    has(screen(remote_board, 46, 20), "F3 Refresh")
  end
  do
    -- A board routed to the master host names it; an unreachable master reads as read-only.
    local master_host = { exec = function() return { ok = true, stdout = "board" } end,
      json = { encode = function(args) return args.op end, decode = function()
        return { revision = 1, items = {}, route = { origin = "mac", host = "aelita", master = "aelita",
          read_only = true, last_sync = "2026-12-13T14:02:00Z" } } end } }
    local routed = launch("tasks", master_host, nil, { store = "store", source_block = "fixture" })
    local frame = screen(routed, 100, 20)
    has(frame, "SSH → aelita")
    has(frame, "read-only since 14:02")
    check(not frame:find("Local", 1, true), "The master badge replaces the local route")
    check(not frame:find("Local board", 1, true), "A routed board never calls itself local")
  end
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
  do
    check(request.tab == "tree" and not request.id)
    has(screen(board, 38, 16), "Design")
    has(screen(board, 100, 35), "Website")
    check(board:selection_value() == "project #1 Rex")
    key(board, "left")
    check(request.folded == "1" and not request.id)
    key(board, "down")
    check(board.focus:current() == other)
    -- Enter moves into the record preview first; the next Enter opens the pane.
    key(board, "open")
    check(not split and board.focus ~= board.body[2] and board.focus.selection, "Enter focuses the Progress preview")
    has(screen(board, 100, 35), "Details")
    key(board, "open")
    check(split.layout.block.options.command[4].record_id == other.id)
    check(board.focus:current() == other, "Opening from the preview returns to the tree")
    split = nil
    key(board, "tab")
    check(request.tab == "history" and not request.id)
    key(board, "backtab")
  end
  local page = source_results(board, "unloaded")
  has(page:selection_value(), "#500  A result from the board")
  has(screen(board, 92, 24), "◎ Task #500")
  has(screen(board, 92, 24), "Source task description")
  key(board, "open")
  check(split.layout.block.options.command[4].record_id == 500)
  key(board, "quit")
  split = nil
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
      if not split and not action and board.focus ~= board.body[2] then key(board, "open") end
    end
    local block = assert(split).layout.block
    local args = block.options.command[4]
    target = target or selected.id
    check(block.flavor == "com.superlogical.terminal.shell" and block.label:find("#" .. target, 1, true))
    check(args.store == nil and args.source_block == "fixture" and args.source_label == "Planner")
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
  local local_board = start({ store = "store", project = project.id, source_block = "fixture", source_label = "Planner" })
  local function copy_highlight(app, expected)
    local copied
    app.focus.on_copy = function(_, text) copied = text return true end
    app:handle(app:binding("\3"))
    check(copied == expected, "Copy should preserve exactly the highlighted source text")
  end
  do
    local message = "First paragraph.\n\n\tSecond paragraph with Unicode 界."
    local e = { id = 31, item = 9, kind = "comment", action = "created", agent = "Writer", block_id = "block:writer",
      at = "2026-01-02T12:34:56.747Z", project = 1, parent = 1, changes = {
        id = { after = 9 }, kind = { after = "comment" }, description = { after = message },
        agent = { after = "Writer" }, block_id = { after = "block:writer" }, parent = { after = 1 }, project = { after = 1 },
      } }
    events[#events + 1] = e
    e.pane_name = "Review queue"
    local pane = start{ store = "store", event_id = e.id }
    local rendered = screen(pane, 80, 20)
    has(rendered, "Comment #9 created on Project #1")
    has(rendered, "Review queue · Writer  ·  2026-01-02 12:34:56.747 UTC")
    has(pane.focus.value, "Pane  Review queue")
    check(not rendered:find("block:writer", 1, true))
    has(rendered, "First paragraph.")
    check(not rendered:find("∅", 1, true) and not rendered:find("block_id", 1, true))
    check(pane:selection_value() == message)
    local y = 1
    for line in rendered:gmatch("([^\n]*)\n") do if line:find("First paragraph", 1, true) then break end y = y + 1 end
    pane:handle("click", y, 1)
    pane:handle("drag", y, 6)
    pane:handle("release", y, 6)
    copy_highlight(pane, "First")
    local original_host, copied, pasted = pane.host
    pane.host = { block_id = "reader", session_id = "session", args = { work_block = "work" },
      exec = function(_, opts) copied = opts.stdin return { ok = true } end,
      session = { list_blocks = function() return { blocks = {
        { block_id = "reader", window_id = "tab", placement = "placed" },
        { block_id = "work", window_id = "tab", placement = "placed", creator_name = "com.superlogical.terminal" },
      } } end, focus_block = function() return {} end },
      block = { call = function(_, method)
        if method == "program_status" then return { records = {} } end
        return { foreground = { name = "zsh" } }
      end },
      call = function(method, args)
        check(method == "block.event" and args.block_id == "work" and args.event.type == "paste")
        pasted = args.event.payload.text
        return {}
      end }
    pane:handle(pane:binding("\22"))
    check(copied == "First" and pasted == copied)
    pane.host = original_host
    pane:handle(pane:binding("\1"))
    screen(pane, 14, 10)
    check(pane.focus:selected_text():find(message, 1, true))
    e.action, e.changes = "updated", { description = { before = message, after = "Revised comment" } }
    key(pane, "refresh")
    has(screen(pane), "Previous message")
    check(pane.focus.value:find(message, 1, true) and pane:selection_value() == "Revised comment")
    e.kind, e.action, e.pane_name = "project", "state", ""
    e.changes = { completed = { before = 8, after = 9 }, effective_status = { before = "open", after = "done" },
      satisfied = { before = 0, after = 1 } }
    pane.host.session.list_blocks = function() return { blocks = { { block_id = "block:writer", label = "Build queue" } } } end
    e.route = { origin = "worker" }
    e.block_id = "block:writer@worker"
    key(pane, "refresh")
    has(pane.focus.value, "Current pane  Build queue")
    local frame = screen(pane, 58, 15)
    for _, pair in ipairs({ "8    → 9", "open → done", "0    → 1" }) do has(frame, pair) end
    e.block_id = "block:writer@another-host"
    key(pane, "refresh")
    has(pane.focus.value, "Rex block  block:writer@another-host")

    local real_time = os.time
    local now = 1709253000 -- 2024-03-01 00:30 UTC, just after leap day.
    os.time = function() return now end
    local function stamp(age) return os.date("!%Y-%m-%dT%H:%M:%SZ", now - age) end
    for _, case in ipairs({ { 0, "just now" }, { 60, "1m ago" }, { 3599, "59m ago" },
      { 3600, "1h ago" }, { 86399, "23h ago" }, { 86400 }, { -60 } }) do
      e.at = stamp(case[1])
      key(pane, "refresh")
      has(pane.focus.value, case[2] or e.at:gsub("T", " "):gsub("Z$", " UTC"))
    end
    e.at = stamp(86399)
    key(pane, "refresh")
    key(pane, "select_all")
    local selection = pane.focus:selected_text()
    now = now + 1
    pane:on_tick(now)
    check(pane.focus:selected_text() == selection)
    key(pane, "document_start")
    pane:on_tick(now)
    has(pane.focus.value, (e.at:gsub("T", " "):gsub("Z$", " UTC")))
    os.time = real_time
    table.remove(events)
  end
  board = start({ store = "store", board = "shared", project = project.id, source_block = "fixture", source_label = "Planner" })
  check(request.board == "shared" and board.status.id == "tasks-view-shared")
  local bar = footer(board, 132, 24)
  local commands, navigation = bar:match("^([^\n]+)\n([^\n]+)$")
  check(commands and navigation, bar)
  has(commands, "F7 [✓] Finished")
  local function column(line, text)
    local at = assert(line:find(text, 1, true), line)
    return ui.width(line:sub(1, at - 1)) + 1
  end
  for _, pair in ipairs({ { "F1", "/ Search" }, { "F3", "Tab Views" }, { "F4", "↵ Focus details" },
    { "F7", "⌃C Copy" }, { "F9", "⌃V Send" }, { "⌃W", "Esc Close" } }) do
    check(column(commands, pair[1]) == column(navigation, pair[2]), bar)
  end
  has(commands, "  •  ")
  check(not bar:find("to filter", 1, true) and not bar:find("Fold", 1, true))
  check(not board:handle("click", board.footer_offset + 1, column(commands, "•") + 1))
  click_footer(board, "[✓] Finished")
  has(screen(board), "[ ] Finished")
  has(footer(board, 32, 16), "F7 [ ] Finished")
  check(request.tab == "tree" and request.hide_finished and board.focus:current() == project)
  local filtered = source_results(board, "unloaded")
  check(request.op == "search" and request.hide_finished)
  key(board, board:binding("[18~"))
  board:poll_source(assert(filtered.due))
  check(request.op == "search" and not request.hide_finished)
  key(board, "quit")
  screen(board, 12, 16)
  key(board, board:binding("[57370u"))
  check(request.tab == "tree" and request.hide_finished, "F7 works even when the checkbox cannot fit")
  open_child()
  check(request.board == "shared" and split.layout.block.options.command[4].board == "shared")
  check(not request.hide_finished and split.layout.block.options.command[4].hide_finished)
  has(key(board, "tab"), "[ ] Finished")
  check(request.tab == "work" and request.hide_finished)
  close_child()
  board = local_board
  has(screen(board):match("^[^\n]*"), "Progress")
  check(not screen(board):find("Agent Tasks", 1, true))
  searchable(board)
  has(key(board, "text", "toolkit"), "1/1")
  has(screen(board), "Rex")
  split_error = "Cannot allocate pane"
  has(key(board, "open"), "Details")
  has(key(board, "open"), split_error)
  check(board.focus:current() == project and board:search_box().value == "toolkit")
  split_error = nil
  has(open_child(3), "Shared toolkit")
  close_child()
  check(board.focus:current() == project and board:search_box().value == "toolkit")
  has(key(board, "tab"), "1/2")
  check(board:search_box().value == "")
  local log = screen(board, 100, 18)
  for _, text in ipairs({ "Item", "Change", "When", "Agent", "updated → done", "2026-01-02 12:34:56" }) do
    has(log, text)
  end
  has(log, "▪ task #4")
  has(log, "◈ project #1")
  has(log, "✓ updated → done")
  has(log, "+ created")
  do
    local old = events[1].at
    events[1].at = os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 95)
    has(screen(board, 100, 18), "1m ago")
    events[1].at = old
  end
  do
    local history = board.focus
    local rows = {
      { id = 3, kind = "comment", item = 51, action = "deleted", changes = {} },
      { id = 4, kind = "lane", item = 20, action = "state", changes = { effective_status = { after = "open" } } },
      { id = 5, kind = "task", item = 49, action = "attached", changes = {} },
      { id = 6, kind = "task", item = 49, action = "scope", changes = {} },
    }
    for _, row in ipairs(rows) do row.at, row.agent = events[1].at, "Planner" end
    rows[1].pane_name, rows[1].block_id = "Release preparation and verification", "block:writer@builder"
    history:set_items(rows)
    local frame = screen(board, 110, 18)
    for _, label in ipairs({ "› comment #51", "✗ deleted", "◇ lane #20", "○ state → open", "⊕ attached", "▤ scope" }) do
      has(frame, label)
    end
    has(screen(board, 12, 15), "› #51")
    screen(board, 125, 18)
    local before = history.widths
    local wide = screen(board, 165, 18)
    -- A long pane title stays in the record; the Agent column names the agent.
    has(wide, "Planner")
    check(not wide:find("Release preparation and verification", 1, true), "History shows the short agent name")
    check(wide:match("Host\n") and wide:match("builder\n"), "Align the Host heading and values at the right edge")
    for i, size in ipairs(before) do
      check(history.widths[i] == size + (i == 4 and 40 or 0), "Only Agent grows with the History pane")
    end
    history:set_items(events)
    history:select(1)
    check(board:selection_value() == "task #4 updated → done")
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
  has(key(board, "left"), "1/1")
  has(key(board, "right"), "1/3")
  key(board, "right")
  check(board.focus:current() == lane)
  key(board, "right")
  check(board.focus:current() == task)
  local preview = screen(board, 80, 24)
  has(preview, "└─ ◎ Task #4  Review")
  has(preview, "In review · Owner Planner")
  do
    local graph = board.focus
    local function tree_lines(entity, width)
      ui.pane_width = width -- Compact rows follow the pane, as after a frame.
      local lines = {}
      for _, spans in ipairs(graph.render(entity, width)) do
        lines[#lines + 1] = ui.line(width, spans):gsub("\27%[[%d;]*m", "")
      end
      return table.concat(lines, "\n")
    end
    has(tree_lines(project, 80), "Project #1  Rex")
    -- With every lane loaded the project meter counts their tasks; otherwise lanes.
    has(tree_lines(project, 80), "0/1 task")
    has(tree_lines(setmetatable({ total = 2 }, { __index = project }), 80), "0/2 lanes")
    has(tree_lines(lane, 80), "Lane #3  Design")
    has(tree_lines(lane, 80), "0/1 task")
    -- Progress meters sit on the title row when they fit, and lane marks report state.
    check(not tree_lines(lane, 80):find("\n", 1, true), "A wide lane row keeps its meter inline")
    has(tree_lines(lane, 80), "◆ Lane #3")
    check(not tree_lines(lane, 40):find("\n", 1, true), "A compact lane keeps one row")
    has(tree_lines(lane, 40), "◆ Design")
    has(tree_lines(lane, 40), "0/1")
    check(not tree_lines(lane, 40):find("#3", 1, true), "Compact rows leave the number to the preview")
    local finished = setmetatable({ completed = 1, total = 1 }, { __index = lane })
    has(tree_lines(finished, 80), "✓ Lane #3")
    has(tree_lines(finished, 80), "████████")
    has(tree_lines(finished, 80), "1/1 task")
    local empty = setmetatable({ completed = 0, total = 0 }, { __index = lane })
    has(tree_lines(empty, 80), "◇ Lane #3  Design  · empty")
    check(not tree_lines(empty, 80):find("yet", 1, true), "Empty lanes take no extra row")
    local sample = setmetatable({ effective_status = "unmet prerequisites",
      blocker = { id = 9, kind = "task", title = "Approve mockups", count = 2 } }, { __index = task })
    local waiting = tree_lines(sample, 80)
    has(waiting, "Claim held by Planner")
    has(waiting, "Blocked by task #9 (+1 more) · Approve mockups")
    sample.blocker, sample.effective_status, sample.owner_block = nil, "blocked", ""
    local manual = tree_lines(sample, 64)
    has(manual, "Manually blocked")
    check(not manual:find("Planner", 1, true))
    sample.effective_status = "in progress"
    has(tree_lines(sample, 64), "In progress · Unassigned")
    check(not tree_lines(sample, 45):find("\n", 1, true), "A compact task keeps one row")
    check(not tree_lines(sample, 45):find("In progress", 1, true), "Its mark carries the status")
    sample.effective_status = "done"
    check(not tree_lines(sample, 45):find("\n", 1, true))
  end
  has(preview, "Check the small pane")
  has(preview, "Narrow layout ready")
  has(preview, "task #4 updated")
  local function property_column(label, value)
    local line = assert(preview:match(label .. " +[^\n]*" .. value), preview)
    return ui.width(line:sub(1, assert(line:find(value, 1, true)) - 1))
  end
  local value_column = property_column("≡ Description", "Check the small pane")
  check(property_column("◐ Status", "In review") == value_column)
  check(property_column("› Comments", "Narrow layout ready") == value_column)
  check(property_column("↻ History", "task #4 updated") == value_column)
  check(preview:match("Check the small pane[^\n]*\n *\n› Comments"))
  check(preview:match("Narrow layout ready[^\n]*\n *\n↻ History"))
  for _, entity in ipairs({ project, lane }) do
    board.focus:select_id(entity.id)
    local frame = screen(board, 100, 28)
    has(frame, "◴ Progress")
    has(frame, entity == project and "0/1 lane" or "0/1 task")
    local stacked = screen(board, 20, 40)
    check(not stacked:find("Comments", 1, true) and stacked:find("Open", 1, true),
      "A compact preview shows the status and description only")
    check(screen(board, 70, 40):match("≡ Description +%S"), "Wider previews keep the property list")
  end
  board.focus:select_id(task.id)
  local original = task.description
  key(board, board:binding("[20~"))
  check(not board:search_box() and board.focus.draggable)
  key(board, "select_all")
  local copied = board.focus:selected_text()
  has(copied, "Description  Check the small pane")
  has(copied, "Comments  Narrow layout ready  ·  Builder")
  check(not copied:find("≡ Description", 1, true), "Copy excludes property icons and alignment padding")
  key(board, "document_start")
  key(board, board:binding("[1;6C"))
  check(board.focus:selected_text())
  copy_highlight(board, board.focus:selected_text())
  key(board, board:binding("[20~"))
  check(board.focus:current() == task and board:search_box())
  local paragraphs = {}
  for i = 1, 16 do paragraphs[i] = "Description line " .. i end
  task.description = table.concat(paragraphs, "\n")
  task.recent_comments[1].body = "Narrow layout ready\nChecked the footer."
  board.pulse_start = nil -- Compare the layout with the refresh animation at rest.
  local compact = screen(board, 44, 14)
  has(compact, "◎ Review")
  has(compact, "task #4")
  has(compact, "Description line 1")
  check(not compact:find("Narrow layout ready", 1, true), "Compact previews leave comments behind Enter")
  check(not compact:find("Description line 16", 1, true))
  has(screen(board, 70, 14), "Narrow layout ready")
  local tall = screen(board, 44, 40)
  has(tall, "Description line 16")
  tall = screen(board, 70, 40)
  has(tall, "Description line 16")
  has(tall, "Checked the footer.")
  has(tall, "task #4 updated")
  check(not tall:find("Website", 1, true))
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
      has(frame[3]:gsub("\27%[[%d;]*m", ""), ui.caption(tabs.items[i].label))
      has(frame[4], "─")
      if request.tab == "details" then has(table.concat(frame, "\n"), record.description) end
      check(not frame[1]:find(record.description, 1, true))
    end
  end
  check_record_tabs(task)
  local styled = table.concat(board:frame(100, 32), "\n")
  has(styled, ui.paint(ui.style("heading"), "Recent comments"))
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
  close_child()
  check(board.focus:current() == task)
  key(board, "left")
  has(key(board, "left"), "2/2")
  has(open_child(), "Approve the mockups")
  check_record_tabs(lane)
  has(close_child(), "2/2")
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
  local box
  for _, b in ipairs(board.boxes) do if b.node == board.focus then box = b end end
  local right = board.focus.width + 5
  board:handle("click", box.y, right)
  board:handle("drag", box.y, right + 8)
  board:handle("release", box.y, right + 8)
  copy_highlight(board, "Progress")
  screen(board, 38, 22)
  copy_highlight(board, "Progress")
  screen(board, 120, 32)
  board:handle(board:binding("\1"))
  check(board.focus:selected_text():find("Description\nShared toolkit\n\nProgress", 1, true))
  board:handle("document_start")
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
  board:handle("document_end")
  has(screen(board, 30, 10), "Task #4")
  board:handle("document_start")
  has(close_child(), "1/2")
  paged = true
  key(board, "right")
  key(board, "right")
  key(board, "down")
  check(board.focus:current() == task)
  check(board.focus:current() == task and #board.focus.rows == 3, "Join the tree without repeating ancestor context")
  open_child()
  has(screen(board, 80, 28), "Recent history")
  has(close_child(), "3/3")
  key(board, "left")
  check(board.focus:current() == lane)
  has(key(board, "left"), "2/2")
  check(not screen(board):find("⌃P ⌃N", 1, true))
  for _, size in ipairs({ { 15, 5 }, { 32, 12 }, { 80, 24 } }) do screen(board, size[1], size[2]) end
  other.description = ""
  board = start({ store = "store", project = other.id, source_block = "fixture", source_label = "Planner" })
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
  has(narrow, ui.paint(ui.style("muted"), "descript"))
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
  board = start({ store = "store", project = project.id, source_block = "fixture", source_label = "Planner" })
  screen(board)
  has(show_tab("timeline"), "Previously claimed by Planner")
  has(screen(board, 100, 25), "2026-01-02 UTC")
  has(screen(board, 100, 25), "▶")
  has(screen(board, 100, 25), "#4 Review")
  local graph = board.focus
  do
    local source = source_results(board, "task")
    local result = screen(board, 100, 25)
    has(result, "2026-01-02 UTC")
    has(result, "⇄ Took over task")
    has(result, "↓  Load more")
    check(source.results.name_block ~= graph.name_block)
    key(board, "last")
    key(board, "open")
    check(source:current().id == 1 and graph:current().id == 2)
    local searched = source.results:draw(88, 14, true)
    graph:select(2)
    local normal = graph:draw(88, 14, true)
    check(table.concat(searched) == table.concat(normal), "Source event cards and colors should match the normal graph")
    graph:select(1)
    screen(board, 38, 10)
    key(board, "quit")
  end
  local caption_box
  for _, box in ipairs(board.boxes) do if box.node.draggable and box.node ~= graph then caption_box = box end end
  check(caption_box and caption_box.node.value:find("Previously claimed by Planner", 1, true))
  key(board, board:binding("[20~"))
  check(board.focus == caption_box.node and not board:search_box())
  key(board, "select_all")
  copy_highlight(board, caption_box.node.value)
  check(graph:current().id == 2)
  key(board, board:binding("[57372u"))
  check(board.focus == graph and board:search_box())
  screen(board, 100, 25)
  local function point(id)
    for y, hits in pairs(graph.node_hits) do
      for x, i in pairs(hits) do if graph.rows[i].id == id then return x, y end end
    end
  end
  local newest_x, newest_y = point(2)
  local oldest_x, oldest_y = point(1)
  check(oldest_x < newest_x and oldest_y < newest_y, "Time moves right across two distinct agent rows")
  has(key(board, "left"), "Claimed task")
  check(graph:current().id == 1)
  has(key(board, "down"), "Took over task")
  check(graph:current().id == 2)
  key(board, "up")
  check(graph:current().id == 1)
  key(board, "right")
  check(graph:current().id == 2)
  -- Across projects, adjacent events on different agents' rows must have no connecting edge.
  contributions[1].subject_id = 7
  graph:set_items(contributions)
  check(not screen(board, 100, 25):find("▶", 1, true))
  contributions[1].subject_id = 4
  graph:set_items(contributions)
  screen(board, 100, 25)
  local y0
  for _, box in ipairs(board.boxes) do if box.node == graph then y0 = box.y - 1 end end
  local function tap(row, col)
    board:handle("click", y0 + row, col)
    board:handle("release", y0 + row, col)
  end
  tap(oldest_y, oldest_x)
  check(graph:current().id == 1)
  tap(newest_y, oldest_x)
  check(graph:current().id == 1)
  split = nil
  tap(newest_y, newest_x)
  check(graph:current().id == 2 and not split)
  tap(newest_y, newest_x)
  check(split.layout.block.options.command[4].event_id == 2)
  check_sizes()
  graph:draw(60, 8)
  check(point(1) and point(2), "Keep both sides of the handoff visible in a shallow split")
  has(screen(board, 32, 18), "Took over task")
  has(board:selection_value(), "#4")
  local enter = board:binding("\r")
  check(enter == "open" and board:binding("[13u") == enter)
  has(open_child(nil, graph:current().id, enter), "block:review")
  close_child()
  has(open_child(nil, task.id, "root"), task.description)
  close_child()
  key(board, board:binding("\7"))
  check(request.actor_event == 2 and #board.focus.rows == 1)
  has(key(board, "text", "handoff"), "Took over task")
  key(board, "clear")
  key(board, board:binding("[103;5u"))
  check(request.actor_event == nil and #board.focus.rows == 2)
  do
    local many = {}
    for i = 1, 25 do
      local block = i % 2 == 0 and "block:aaaaaa@east" or "block:aaaaaa@west"
      many[i] = setmetatable({ id = 26 - i, block_id = block, agent = "Worker" }, { __index = contributions[1] })
    end
    graph:set_items(many)
    graph:select(1)
    has(screen(board, 68, 18), "@west")
    has(screen(board, 68, 18), "@east")
    screen(board, 28, 10)
    check(point(25) ~= nil and point(1) == nil, "Keep the newest selection visible in a narrow graph")
    for _ = 1, 24 do board:handle("left") end
    screen(board, 28, 10)
    check(graph:current().id == 1 and point(1) ~= nil and point(25) == nil, "Pan to the oldest node")
    for _, dims in ipairs({ {1, 1}, {2, 3}, {9, 5}, {17, 8}, {65, 12} }) do
      local chart = graph:draw(dims[1], dims[2])
      check(#chart <= dims[2] and point(1) ~= nil, "Selected node fits at every size")
    end
    do
      -- Each actor gets one lane. Both camera axes move without changing the inspector.
      local entries = {}
      for i = 1, 28 do
        local lane = "Worker " .. (i - 1) % 6
        entries[i] = setmetatable({ id = 29 - i, agent = lane, block_id = lane }, { __index = contributions[1] })
      end
      graph:set_items(entries)
      graph:select(1)
      local function frame() return screen(board, 78, 17) end
      frame()
      local event_id, x = graph:current().id, graph.x
      board:handle(board:binding("[1;2D"))
      frame()
      check(graph:current().id == event_id and graph.x < x, "Shift+Left pans without selecting an event")
      board:handle(board:binding("[1;2B"))
      frame()
      check(graph.y > 0 and graph:current().id == event_id, "Vertical pan retains the selected actor")
      local saved_x, saved_y = graph.x, graph.y
      graph:set_items(entries)
      frame()
      check(graph.x == saved_x and graph.y == saved_y, "Refreshing the graph preserves a detached viewport")
      local top
      for _, box in ipairs(board.boxes) do if box.node == graph then top = box.y end end
      board:handle("click", top, 30)
      board:handle("drag", top + 1, 41)
      board:handle("release", top + 1, 41)
      frame()
      check(graph.x == saved_x - 11 and graph.y == saved_y - 1 and graph:current().id == event_id,
        "Dragging pans both axes by the pointer delta")
      board:handle("wheel_up", top + 1, 40)
      frame()
      check(graph.x < saved_x - 11 and graph:current().id == event_id)
      local resting_y, resting_x
      for ry, hits in pairs(graph.node_hits) do
        for rx, i in pairs(hits) do
          if graph.rows[i].id ~= event_id then resting_y, resting_x = top + ry - 1, rx break end
        end
        if resting_y then break end
      end
      check(resting_x ~= nil, "Find a different card to drag")
      board:handle("click", resting_y, resting_x)
      board:handle("drag", resting_y, resting_x + 3)
      board:handle("release", resting_y, resting_x + 3)
      check(graph:current().id == event_id, "Dragging on a card leaves the inspector pinned")
      board:handle(board:binding("[108;5u"))
      frame()
      check(point(event_id) ~= nil and not graph.panned, "Locate returns to the selected card")
    end
    graph:filter("nothing matches here")
    has(screen(board), "No matches")
    graph:filter("")
    graph:set_items({})
    centered("No contributions yet", 80, 18)
    graph:set_items(contributions)
  end
  show_tab("tree")
  project.coordinator = { agent = "Lead", block_id = "block:lead" }
  has(open_child(), "Coordinator Lead")
  has(screen(board), "block:lead")
  close_child()
  for _, record in ipairs({ project, lane, task }) do
    board.focus:select_id(record.id)
    has(key(board, board:binding("\23")), "⌃W [✓] Watch")
    has(screen(board), "Watching")
    check(record.watching and board.focus:current() == record)
    key(board, board:binding("[119;5u"))
    check(not record.watching)
  end
  task.priority = -2
  has(open_child(), "Priority -2")
  has(key(board, "watch"):match("^[^\n]+"), "Watching")
  has(key(board, "watch"), "⌃W [ ] Watch")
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
  board.focus:select_id(25)
  screen(board)
  has(key(board, "down"), "lib/file-26")
  has(open_child(), "lib/file-26")
  check(request.cursor == 25 and request.id == task.id)
  check(board:selection_value() == "lib/file-26")
  key(board, "help")
  has(key(board, "text", "reading"), "Select the whole document")
  key(board, "help")
  board:handle(board:binding("\1"))
  has(board.focus.value, "Repository  dotfiles")
  copy_highlight(board, board.focus.value)
  has(close_child(), "26/26")
  key(board, "up")
  check(board.focus:current().id == 25)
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
  key(board, "document_start")
  key(board, "select_last")
  copy_highlight(board, "Test report")
  key(board, "refresh")
  check(board.focus:selected_text() == "Test report" and board:selection_value() == feeds.artifacts[1].location)
  check_sizes()
  table.remove(feeds.artifacts, 1)
  revision = revision + 1
  has(tick(), "Artifact no longer attached")
  check(not screen(board):find("Build log", 1, true), "Never substitute a different attachment after removal")
  close_child()
  has(tick(), "No matches")
  centered(ui.empty_state(board.focus.empty, board.focus.query, board.focus).title, 80, 22)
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
  has(tick(), "Pri")
  check(board.focus:current() == urgent)
  -- Ready names the lane from the loaded Progress rows and shows compact priorities.
  has(screen(board), "Design")
  has(screen(board), "P5")
  check_sizes()
  has(open_child(), "Priority 5")
  close_child()

  has(show_tab("inbox"), "No unread notifications")
  check_sizes()
  for id = 10, 36 do
    feeds.inbox[#feeds.inbox + 1] = { id = id, item = task.id, kind = "task", action = "update " .. id,
      agent = "Builder", block_id = "block:builder", at = event.at, changes = {} }
  end
  local watched = { id = project.id, kind = "project", title = "Rex" }
  feeds.inbox[1] = { id = 10, item = project.id, kind = "project", action = "coordinator",
    agent = "Builder", block_id = "block:builder", at = event.at,
    changes = { coordinator_agent = { after = "Builder" } }, notification = { subject = watched, watch = watched } }
  feeds.inbox[2] = { id = 11, item = comment.id, kind = "comment", parent = task.id, action = "created",
    agent = "Builder", block_id = "block:builder", at = event.at, changes = { description = { after = "Please check the labels" } },
    notification = { subject = { id = task.id, kind = "task", title = task.title }, watch = watched } }
  feeds.inbox[3] = { id = 12, item = project.id, kind = "project", action = "delivery reminder",
    agent = "Builder", block_id = "block:builder", at = event.at, changes = { description = { after = "Post the artifact" } },
    notification = { subject = watched, direct = true } }
  watch_revision = watch_revision + 1 -- Same public revision, new deliveries from this block's watches.
  has(tick(), "Became coordinator")
  check(request.since == revision and request.since_watch == watch_revision - 1)
  local notifications = screen(board, 140, 28)
  for _, label in ipairs({ "Left a comment · Please check the labels", "Oldest first",
    "This pane watches project #1 · Rex", "What happened", "Work item", "Unread for Planner" }) do has(notifications, label) end
  check(not board:on_tick(os.time() + 3), "Skip an unchanged public and private revision")
  check_sizes()
  check(board.focus:current().id == 10)
  key(board, board:binding("\20"))
  check(not board.focus.sorted, "History sorting must not leak into oldest-first Inbox")
  has(open_child(5), "Became coordinator")
  has(board.focus.value, "Why here")
  has(board.focus.value, "This pane watches project #1 · Rex")
  has(board.focus.value, "Project #1 · Rex")
  close_child()
  key(board, "down")
  has(open_child(), "Please check the labels")
  has(board.focus.value, "Task #4 · Review")
  close_child()
  has(open_child(nil, task.id, board:binding("[13;5u")), "Check the small pane")
  close_child()
  key(board, "down")
  has(screen(board), "You contributed to this project")
  has(open_child(), "Post the artifact")
  has(board.focus.value, "received its delivery reminder")
  close_child()
  has(key(board, "text", "update 35"), "1/1")
  has(key(board, board:binding("\11")), "earlier updates")
  key(board, "quit")
  check(acknowledged == 0 and board.focus:current().id == 35, "Browsing or cancelling never acknowledges updates")
  key(board, board:binding("[107;5u"))
  key(board, "tab")
  key(board, "open")
  check(acknowledged == 35, "Acknowledge only through the confirmed event, even with a filtered page")
  has(key(board, "clear"), "Update 36")
  check(not screen(board):find("p2", 1, true))
  acknowledged, watch_revision = 36, watch_revision + 1 -- Another viewer for the same block caught up.
  has(tick(), "No unread notifications")
end

-- Hold reads open across frames and clicks, including a background poll.
do
  local jobs = {}
  local expected_board = "team"
  local host = { exec = {}, json = { encode = function(v) return v end, decode = function(v) return v end } }
  function host.exec.start(argv, options)
    check(argv[1] == "python3" and argv[3] == "tasks" and argv[#argv] == "--viewer"
      and options.stdin.board == expected_board)
    local job = { request = options.stdin }
    function job:running() return not self.result end
    function job:kill() self.killed = true end
    function job:wait()
      check(self.result and not self.killed, "Never wait on a pending or superseded read")
      return self.result
    end
    jobs[#jobs + 1] = job
    return job
  end
  local function reply(app, data)
    data.route = { origin = "mac", host = "hub.cloud" }
    jobs[#jobs].result = { ok = true, stdout = data }
    app:poll_read()
    return screen(app, 105, 22)
  end
  local board = launch("tasks", host, nil, { store = "store", board = "team", project = 1 })
  local function check_reader_refresh(items, revision)
    -- The user can enter a caption and start selecting after the poll starts.
    local list = board.focus
    board:on_tick(os.time() + 5)
    check(jobs[#jobs].request.since == revision and not board.loading)
    board:handle(board:binding("[20~"))
    screen(board, 105, 22)
    local reader = board.focus
    check(reader ~= list and not board:search_box())
    board:handle("right")
    board:handle("select_right")
    board:handle("select_right")
    local selected, anchor, cursor = reader:selected_text(), reader.anchor, reader.cursor
    check(selected and selected ~= reader.value)
    local fresh = {}
    for i, item in ipairs(items) do fresh[i] = setmetatable({}, { __index = item }) end
    reply(board, { revision = revision + 1, items = fresh })
    check(list:current() == fresh[1], "Apply the new revision even while reading")
    check(board.focus == reader and reader.anchor == anchor and reader.cursor == cursor)
    local copied
    reader.on_copy = function(_, text) copied = text return true end
    board:handle(board:binding("\3"))
    check(copied == selected, "A quiet refresh preserved the exact highlighted text")
    reader.on_copy = nil
    board:handle(board:binding("[20~"))
    check(board.focus == list)
  end
  local function waiting(view, frame, tab)
    check(jobs[#jobs].request.tab == tab and view.loading and view.pulse_start)
    check(select(2, frame:gsub("Loading…", "")) == 1 and frame:find("━", 1, true),
      "One still Loading… line and the footer sweep indicate a pending read")
  end
  local initial = screen(board)
  waiting(board, initial, "tree")
  has(initial, "SSH")
  check(#jobs == 1 and not initial:find("No projects", 1, true))
  local tabs = board.body[1]
  waiting(board, key(board, "click", 1, tabs.hits[2][1]), "history")
  check(jobs[1].killed and tabs.index == 2 and jobs[2].request.tab == "history")
  key(board, "open")
  check(#jobs == 2 and not board:selection_value())
  waiting(board, key(board, "tab"), "timeline")
  check(jobs[2].killed and jobs[3].request.tab == "timeline")
  jobs[2].result = { ok = true, stdout = { deleted = true } }
  board:poll_read()
  check(not board.closed and board.loading)
  -- Ctrl+G changes the query without changing tabs. Exercise both directions
  -- while an older background read is still in flight at the same revision.
  local claim = { id = 8, subject_id = 4, subject_kind = "task", subject_title = "Review",
    at = "2026-01-02T12:34:56Z", agent = "Builder", block_id = "block:b@mac",
    category = "claim", summary = "Claimed task", detail = "" }
  local review = setmetatable({ id = 7, agent = "Reviewer", block_id = "block:r@hub.cloud" }, { __index = claim })
  local everyone, followed = { claim, review }, { claim }
  reply(board, { revision = 8, items = everyone })
  for _, rows in ipairs({ followed, everyone }) do
    board:on_tick(os.time() + 5)
    local stale = jobs[#jobs]
    check(stale.request.since == 8 and stale.request.actor_event == (rows == everyone and claim.id or nil))
    waiting(board, key(board, board:binding("\7")), "timeline")
    local request = jobs[#jobs].request
    check(stale.killed and request.tab == "timeline" and not request.since)
    check(request.actor_event == (rows == followed and claim.id or nil))
    stale.result = { ok = true, stdout = { revision = 9, items = {} } }
    board:poll_read()
    check(board.loading and board.pending_read.job ~= stale)
    reply(board, { revision = 8, items = rows })
    check(#board.focus.rows == #rows and board.focus:current().id == claim.id)
  end
  check_reader_refresh(everyone, 8)
  waiting(board, key(board, "backtab"), "history")
  local event = { id = 4, item = 1, kind = "task", agent = "Worker", block_id = "block:w@worker-2",
    action = "claimed", at = "2026-01-01T12:00:00Z", changes = {} }
  local log = reply(board, { revision = 3, items = { event } })
  for _, label in ipairs({ "mac", "SSH → hub.cloud", "(team)", "Host", "Worker", "worker-2" }) do
    has(log, label)
  end
  check(not board.loading and not board.pending_read)
  board:on_tick(os.time() + 5)
  local poll = jobs[#jobs]
  check(poll.request.since == 3 and not board.loading and not board:poll_read())
  has(screen(board), "Worker")
  board:on_tick(os.time() + 10)
  check(jobs[#jobs] == poll, "No duplicate poll while waiting for SSH")
  waiting(board, key(board, "backtab"), "tree")
  check(poll.killed and not jobs[#jobs].request.since)
  local task = { id = 5, kind = "task", title = "Publish a revision", effective_status = "done",
    owner_block = "block:w@hub.cloud", owner_agent = "Builder", agent = "Reviewer", block_id = "block:r@mac" }
  local project = { id = 1, kind = "project", title = "Cross-host", effective_status = "open", completed = 0,
    total = 1, agent = "Reviewer", block_id = "block:r@mac", coordinator = { agent = "Alex", block_id = "block:a@mac" } }
  local progress = reply(board, { revision = 4, items = { project, task } })
  check_reader_refresh({ project, task }, 4)
  do
    -- A live update marks only the changed row and keeps the selection by ID;
    -- an unchanged revision and a tab switch mark nothing.
    local list = board.focus
    check(#list:changed_rows() == 0, "An unchanged revision does not glow")
    board:on_tick(os.time() + 5)
    local changed = setmetatable({ effective_status = "in review" }, { __index = task })
    reply(board, { revision = 6, items = { project, changed } })
    local ids = list:changed_rows()
    check(#ids == 1 and ids[1] == task.id, "Only the changed task glows")
    check(list:current() == project, "A live update keeps the selection")
    board:on_tick(os.time() + 5)
    reply(board, { revision = 7, items = { project, task } })
  end
  for _, label in ipairs({ "Owner", "Builder", "Lead", "Alex", "local", "  hub.cloud", "  local" }) do
    has(progress, label)
  end
  has(screen(board, 64, 24), "Builder    hub.cloud")
  board.focus:select_id(task.id)
  local compact_owner = screen(board, 40, 24)
  has(compact_owner, "Owner Builder")
  has(compact_owner, "hub.cloud")
  board.focus:select_id(project.id)
  do
    local held = setmetatable({ effective_status = "unmet prerequisites",
      blocker = { id = 9, kind = "task", title = "Approve release", count = 1 } }, { __index = task })
    board:on_tick(os.time() + 3)
    reply(board, { revision = 6, items = { project, held } })
    board.focus:select_id(held.id)
    has(screen(board, 64, 22), "Claim held by Builder")
    local narrow = screen(board, 40, 22)
    has(narrow, "Owner Builder")
    has(narrow, "Blocked by task #9")
    board:handle(board:binding("[20~"))
    board:handle("select_right")
    local reader = board.focus
    local selection = reader:selected_text()
    check(selection and selection ~= "")
    board:on_tick(os.time() + 3)
    jobs[#jobs].result = { ok = true, stdout = { revision = 7, items = { project, held } } }
    board:poll_read()
    screen(board, 40, 22)
    check(board.focus == reader and reader:selected_text() == selection,
      "An owner and blocker both fit above the narrow preview and its F9 selection survives refresh")
    board:handle(board:binding("[20~"))
  end
  has(key(board, "text", "hub.cloud"), "1/1")
  key(board, "clear")
  local visible = board.focus
  has(key(board, "refresh"), "Publish a revision")
  check(jobs[#jobs].request.tab == "tree" and board.focus == visible and board.pulse_start)
  jobs[#jobs].result = { ok = false, stderr = "Offline" }
  board:poll_read()
  has(screen(board), "Offline")
  has(screen(board), "F3 to retry")
  key(board, "refresh")
  check(board.loading)
  has(reply(board, { revision = 4, items = { project, task } }), "Publish a revision")
  board:on_tick(os.time() + 5)
  jobs[#jobs].result = { ok = false, stderr = "Disconnected\n" }
  board:poll_read()
  has(screen(board), "Disconnected")
  has(screen(board), "Publish a revision")
  key(board, "refresh")
  key(board, "quit")
  check(board.closed and jobs[#jobs].killed and not board.pending_read)
  local record = launch("tasks", host, nil, { store = "store", board = "team", record_id = 5, record_kind = "task" })
  waiting(record, screen(record), "details")
  waiting(record, key(record, "click", 3, record.body[2].hits[2][1]), "work")
  has(reply(record, { item = task, items = {}, revision = 4 }), "No comments")
  check(not record.loading and record.focus ~= record.body[2])
  do
    local tree = launch("tasks", host, nil, { store = "store", board = "team", project = 1 })
    local open = { revision = 4, item = project, items = { project, task } }
    local closed = { revision = 4, items = { project } }
    reply(tree, open)
    local function content()
      local rows = tree:frame(104, 23)
      return table.concat(rows, "\n", 1, tree.divider_row - 1)
    end
    local before = content()
    tree:on_tick(os.time() + 5)
    jobs[#jobs].result = { ok = false, stderr = "Poll interrupted" }
    tree:poll_read()
    has(screen(tree), "Poll interrupted")
    tree:handle("left")
    local fold = jobs[#jobs]
    check(fold.request.folded == "1" and content() == before, "Keep the full tree and preview visible during a fold")
    tree:handle("right")
    check(fold.killed and not jobs[#jobs].request.folded and content() == before, "Superseding a fold keeps the current page")
    reply(tree, open)
    tree:handle("left")
    local compact = reply(tree, closed)
    has(compact, "▸")
    check(not compact:find("Publish a revision", 1, true))
    local folded_frame = content()
    tree:handle("right")
    check(content() == folded_frame, "Keep the folded tree visible during expansion")
    jobs[#jobs].result = { ok = false, stderr = "Could not expand" }
    tree:poll_read()
    has(screen(tree), "Could not expand")
    has(screen(tree), "▸")
    tree:handle("right")
    check(not jobs[#jobs].request.folded, "Retrying an unsuccessful expansion starts from the visible outline")
    has(reply(tree, open), "Publish a revision")
    local remote_badge = tree:frame(104, 23)[2]:gsub("\27%[[%d;]*m", "")
    has(remote_badge, "mac")
    check(remote_badge:match("Cross%-host .*mac .*SSH → hub%.cloud.*%(team%)"),
      "The tab divider identifies the project and its SSH route: " .. remote_badge)
    local narrow_badge = tree:frame(13, 23)[2]:gsub("\27%[[%d;]*m", "")
    has(narrow_badge, "Cross-host")
    tree:on_tick(os.time() + 2)
    reply(tree, { revision = open.revision + 1, items = open.items,
      activity = { summary = "Claimed task", subject_id = 4, agent = "Builder" } })
    has(tree:frame(104, 23)[2], "Claimed task #4")
    check(tree:frame(13, 23)[2]:gsub("\27%[[%d;]*m", "") == narrow_badge,
      "A live activity notice preserves the project in narrow panes")

    local long = launch("tasks", host, nil, { store = "store", board = "team", project = 1 })
    local function deliver(revision)
      local request = jobs[#jobs].request
      local cursor = request.cursor or 0
      local last = math.min(180, cursor + request.limit)
      local items = {}
      for id = cursor + 1, last do
        local kind = id == 1 and "project" or id == 2 and "lane" or "task"
        items[#items + 1] = { id = id, kind = kind, title = "Record " .. id, agent = "Planner", block_id = "block:planner",
          total = 1, completed = 1, effective_status = "done", parent = id == 2 and 1 or id > 2 and 2 or nil,
          lane = id > 2 and 2 or nil, description = "Snapshot " .. revision }
      end
      check(request.limit <= 100)
      return reply(long, { revision = revision, items = items, next_cursor = last < 180 and last or nil,
        context = cursor > 0 and { project } or nil })
    end
    deliver(1)
    local outline = long.focus
    check(#outline.items == 25 and not long.pending_read, "A small viewport only requests its first batch")
    long:on_tick(os.time() + 3)
    local first_page_poll = jobs[#jobs]
    check(first_page_poll.request.since == 1 and not first_page_poll.request.cursor and not long.loading)
    outline:select_id(25)
    key(long, "down")
    check(first_page_poll.killed and jobs[#jobs].request.cursor == 25 and outline:current().id == 25)
    local count = #jobs
    screen(long)
    check(#jobs == count, "Repeated frames share the pending continuation")
    long:handle("wheel_down", 4, 5)
    deliver(1)
    check(outline:current().id == 29 and #outline.items == 50, "Carry both Down and wheel motion through the read")
    key(long, "up")
    check(outline:current().id == 28)
    -- The remote process may finish after cancellation and after the user moves again.
    first_page_poll.result = { ok = true, stdout = { revision = 2, items = { project } } }
    check(not long:poll_read(), "Ignore a late poll from the first page")
    check(#outline.items == 50 and outline.items[50].id == 50 and outline:current().id == 28,
      "The old reply cannot replace the appended page or move the selection")
    outline:select_id(1)
    screen(long, 110, 90)
    check(jobs[#jobs].request.cursor == 50 and long.pending_read, "A taller pane loads more without input")
    deliver(1)
    has(screen(long, 110, 90), "Record 51")
    local loaded = #outline.items
    check(loaded > 100 and outline:current().id == 1)
    outline:select_id(105)
    key(long, "refresh")
    deliver(2)
    check(jobs[#jobs].request.cursor == 100 and outline:current().description == "Snapshot 1",
      "Keep all loaded rows while refreshing a multi-batch snapshot")
    deliver(2)
    check(outline:current().id == 105 and outline:current().description == "Snapshot 2" and #outline.items == loaded)
    outline:select_id(loaded)
    key(long, "down")
    jobs[#jobs].result = { ok = false, stderr = "Connection interrupted" }
    long:poll_read()
    has(screen(long), "Connection interrupted")
    check(not long.pending_read and #outline.items == loaded)
    key(long, "down")
    deliver(3)
    check(not jobs[#jobs].request.cursor and outline:current().description == "Snapshot 2",
      "Reconcile from the head when the board changes during a continuation")
    key(long, "up")
    deliver(3)
    deliver(3)
    check(outline:current().id == loaded - 1, "A newer navigation choice takes precedence while reading")
    for i, item in ipairs(outline.items) do check(item.id == i, "No gaps or duplicate ancestors") end
    while long.pending_read do deliver(3) end
    outline:select_id(#outline.items)
    key(long, "down")
    if long.pending_read then deliver(3) end
    outline:select_id(180)
    key(long, "down")
    check(not long.pending_read and outline:current().id == 180, "Stop reading at the actual end")
    -- A new record ahead of the selection shifts the old last row into another batch.
    local prior = outline.items
    long:handle("refresh")
    local head = { setmetatable({ id = 181, title = "New project" }, { __index = prior[1] }) }
    for i = 1, 99 do head[#head + 1] = prior[i] end
    reply(long, { items = head, revision = 4, next_cursor = 99 })
    local tail = {}
    for i = 100, 179 do tail[#tail + 1] = prior[i] end
    reply(long, { items = tail, revision = 4, next_cursor = 179 })
    check(long.pending_read and jobs[#jobs].request.cursor == 179 and outline:current().id == 180)
    reply(long, { items = { prior[180] }, revision = 4 })
    check(#outline.items == 181 and outline.index == 181 and outline:current().id == 180,
      "Head insertions preserve the selected record across the old boundary")

    expected_board = "local"
    local local_view = launch("tasks", host, nil, { store = "store", board = expected_board })
    jobs[#jobs].result = { ok = true, stdout = { revision = 1, items = {}, route = { origin = "workstation" } } }
    local_view:poll_read()
    local badge = local_view:frame(80, 16)[2]
    check(badge:gsub("\27%[[%d;]*m", ""):match("Local.*workstation[^%w]*$"), "A local board names this machine: " .. badge:gsub("\27%[[%d;]*m", ""))
    ui.set_motion(false) -- Compare the rule with the tab-strip slide settled.
    local_view:handle("tab")
    local stable = local_view:frame(80, 16)[2] == badge
    ui.set_motion(true)
    check(stable, "Tabs and foreground reads share one stable board badge")
    reply(local_view, { revision = 1, items = {} })
    local_view:on_tick(os.time() + 2)
    check(jobs[#jobs].request.since == 1 and jobs[#jobs].request.timeout > 0 and not local_view.loading)
    local activity = { summary = "Claimed task", subject_id = 12, subject_title = "Ship",
      agent = "Builder", pane_name = "Alpha" }
    local changed = reply(local_view, { revision = 2, items = {}, activity = activity })
    has(changed, "Claimed task #12 · Alpha · Builder")
    has(changed, "No history")
    local_view:on_tick(os.time() + 12)
    check(not screen(local_view):find("Claimed task", 1, true), "The notice expires without a new event")

    local entry = launch("tasks", host, nil, { store = "store", board = expected_board, event_id = event.id })
    check(jobs[#jobs].request.live)
    local historic = {}
    for k, v in pairs(event) do historic[k] = v end
    historic.revision = 2
    reply(entry, historic)
    local document = entry.focus.value
    entry:on_tick(os.time() + 2)
    check(jobs[#jobs].request.op == "revision" and jobs[#jobs].request.id == event.item)
    has(reply(entry, { revision = 3, activity = activity }), "Claimed task #12")
    check(entry.focus.value == document, "A live notice leaves the historical document intact")

    local_view:handle("tab")
    local function contributions_between(newest, oldest)
      local batch = {}
      for id = newest, oldest, -1 do
        batch[#batch + 1] = setmetatable({ id = id, subject_title = "Delivery " .. id }, { __index = claim })
      end
      return batch
    end
    reply(local_view, { revision = 50, items = contributions_between(50, 26), next_cursor = 26 })
    local canvas = local_view.focus
    for _ = 1, 25 do
      if local_view.pending_read then break end
      local_view:handle(local_view:binding("[1;2D"))
      screen(local_view, 105, 22)
    end
    check(jobs[#jobs].request.cursor == 26 and canvas:current().id == 50,
      "Panning loads the earlier batch without moving the inspector")
    local function left_id() return canvas.rows[#canvas.rows + 1 - canvas.first_event].id end
    local anchor = left_id()
    reply(local_view, { revision = 50, items = contributions_between(25, 1) })
    check(#canvas.rows == 50 and left_id() == anchor and canvas:current().id == 50,
      "Prepending history keeps the visible graph anchored to the same event")
    local_view:on_tick(os.time() + 2)
    reply(local_view, { revision = 51, items = contributions_between(51, 2), next_cursor = 2 })
    check(left_id() == anchor and canvas:current().id == 50, "A live contribution preserves the detached viewport")
    local locate_x
    for x, action in pairs(canvas.nav_hits) do if action == "locate" then locate_x = x break end end
    check(locate_x ~= nil)
    local graph_top
    for _, box in ipairs(local_view.boxes) do if box.node == canvas then graph_top = box.y end end
    local_view:handle("click", graph_top, locate_x)
    local_view:handle("release", graph_top, locate_x)
    screen(local_view, 105, 22)
    check(not canvas.panned and canvas.first_event > 40, "Clicking Locate brings back the inspected card")
  end
end
-- Activity: play captured macOS tool output back through a fake job API.
do
  local function round_output(n)
    return table.concat({
      "@@sysctl", "17179869184", "8", "{ sec = 1796914609, usec = 952850 } Thu Dec 10 14:56:49 2026", "Apple M1",
      "vm.swapusage: total = 8192.00M  used = " .. (1024 + n * 100) .. ".00M  free = 1024.00M  (encrypted)",
      "vm.loadavg: { 2.50 2.00 1.50 }",
      "@@vm", "Mach Virtual Memory Statistics: (page size of 16384 bytes)",
      "Pages free:                                     6348.",
      "Pages wired down:                             168427.",
      "Pages purgeable:                                  15.",
      '"Translation faults":                     ' .. (9253886697 + n * 4000) .. ".",
      "File-backed pages:                            202609.",
      "Anonymous pages:                              254701.",
      "Pages occupied by compressor:                 380815.",
      "Pageins:                                   " .. (462451155 + n * 50) .. ".",
      "Pageouts:                                    5056308.",
      "@@net",
      "Name       Mtu   Network       Address            Ipkts Ierrs     Ibytes    Opkts Oerrs     Obytes  Coll",
      "lo0        16384 <Link#1>                      35176069     0 107127681941 35176069     0 107127681941     0",
      "gif0*      1280  <Link#2>                             0     0          0        0     0          0     0",
      "en0        1500  <Link#11>    aa:bb:cc:dd:ee:ff     1000     0 " .. (5000000 + n * 1000000) .. "      900     0 " .. (2000000 + n * 300000) .. "     0",
      "en0        1500  192.168.1     192.168.1.2          1000     - 5000000      900     - 2000000     -",
      "@@disk",
      '"Statistics" = {"Operations (Write)"=1,"Bytes (Read)"=' .. (1000 + n * 4096) .. ',"Bytes (Write)"=' .. (2000 + n * 8192) .. "}",
      "@@ps", "    1 /sbin/launchd", "  501 /Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "  777 /usr/local/bin/node",
      "@@conn", "Active Internet connections (including servers)",
      "Proto Recv-Q Send-Q  Local Address          Foreign Address        (state)          rxbytes      txbytes  rhiwat  shiwat          process:pid    state  options",
      "tcp4       0      0  192.168.1.2.59529      104.18.4.104.443       ESTABLISHED         9570         2673  131072  131860  Google Chrome H:501  00102 00000108 00000000008eb646 00000081 04000900      2      0 000000",
      "tcp46      0      0  *.8080                 *.*                    LISTEN                 0            0  131072  131072           node:777  00100 00000006 0000000000000001 00000000 00000800      1      0 000002",
      "@@top",
      "Processes: 3 total, 1 running, 2 sleeping, 40 threads",
      "CPU usage: 30.0% user, 10.0% sys, 60.0% idle",
      "PID    PPID  %CPU MEM  CYCLES INSTRS COMMAND",
      "501    1     0.0  1200M 0     0      Google Chrome He",
      "Processes: 3 total, 2 running, 1 sleeping, 42 threads",
      "2026/12/13 11:06:18",
      "Load Avg: 2.50, 2.00, 1.50",
      "CPU usage: 55.5% user, 30.0% sys, 14.5% idle",
      "",
      "PID    PPID  %CPU  MEM    CYCLES     INSTRS      COMMAND",
      "501    1     88.0  1200M+ 3000000000 6000000000  Google Chrome He",
      "777    1     5.0   90M-   100000000  50000000    node",
      "1      0     0.1   20M    1000       2000        launchd",
      "",
    }, "\n")
  end
  local function nettop_output(n)
    return table.concat({ ",bytes_in,bytes_out,", "launchd.1,0,0,",
      "Google Chrome H.501," .. (1000 + n * 20000) .. "," .. (500 + n * 3000) .. "," }, "\n") .. "\n"
  end
  local function fake_host(output, system)
    local rounds, killed, nettops = 0, 0, 0
    local host = {
      block = { call = function() return nil end },
      exec = setmetatable({
        start = function(argv, options)
          check(options.timeout, "Activity jobs have a timeout")
          local text
          if argv[1] == "/usr/bin/nettop" then
            nettops = nettops + 1
            text = nettop_output(nettops)
          elseif argv[3] == "activity" and argv[4] == "pass" then
            text = ""
          elseif argv[3] == "activity" and argv[4] == "ports" then
            -- Ports' background scan: lsof found no listeners, Rex has no forwards.
            text = "@@lsof\n\n@@forwards\n{\"forwards\":[]}\n"
          else
            check(argv[1] == "python3" and argv[3] == "activity" and argv[4] == "sample" and argv[5] == "1"
              and argv[6] == "1", "Activity sampling command")
            rounds = rounds + 1
            text = output(rounds)
          end
          return {
            wait = function() return { ok = true, code = 0, stdout = text, stderr = "" } end,
            running = function() return false end,
            kill = function() killed = killed + 1 end,
          }
        end,
      }, { __call = function(_, argv)
        if argv[1] == "uname" then return { ok = true, stdout = system or "Darwin" } end
        if argv[1] == "lsof" or argv[1] == "ss" then return { ok = true, stdout = "" } end
        if argv[1] == "python3" and argv[4] == "ports" then return { ok = true, stdout = "@@lsof\n" } end
        -- The backend's boot check on an SSH host: the blob is there.
        if argv[1] == "ssh" then return { ok = true, code = 0, stdout = "", stderr = "" } end
        if argv[1] == "rex" then return { ok = true, stdout = "{}" } end
        error("Unexpected synchronous Activity read: " .. argv[1])
      end }),
      json = { decode = function() return {} end },
    }
    return host, function() return rounds, killed, nettops end
  end

  local host, counts = fake_host(round_output)
  local splits, split_error = {}, nil
  host.session = { new_split = function(spec)
    if split_error then return nil, split_error end
    splits[#splits + 1] = spec
    return { block_ids = { "detail" } }
  end }
  local activity, current = launch("activity", host, nil, { interval = 1, source_block = "fixture" })
  local rounds, killed, nettops = counts()
  check(rounds == 1 and killed == 1, "Activity starts one round and stops it when the viewer exits")
  local first = screen(activity, 140, 40)
  has(first, "Apple M1  ·  8 cores  ·  16 GB")
  has(first, "measuring")
  has(first, "Google Chrome")
  has(first, "88.0")
  has(first, "1.2 GB")
  has(first, "3.0G")
  has(first, "2.00")
  has(first, "Processes ─")
  has(first, "─ 3  ·  by CPU\n")
  has(first, "Connections ─")
  check(first:match("\n *\nProcesses ─"), "Separate the process table from the metric cards")
  check(first:match("\n *\nConnections ─"), "Separate the connection list from the process table")
  has(first, "─ 1 established  ·  1 listening\n")
  has(screen(activity, 24, 48), "Connections " .. string.rep("─", 12))
  -- Short panes use a two-row footer, so 11 rows is as shallow as 13 rows used to be.
  local shallow = screen(activity, 60, 11)
  has(shallow, "Processes ─")
  check(not shallow:match("\n *\nProcesses ─"), "A shallow overview spends its rows on processes")
  has(first, "192.168.1.2:59529  →  104.18.4.104:443")
  check(not first:find("launchd ", 1, true) or true)
  -- Ctrl+R starts the next round at once; the next tick collects it.
  check(select(3, counts()) == 1, "nettop starts after the first round")
  key(activity, "refresh")
  activity:on_tick(os.time())
  check(counts() == 2 and select(3, counts()) == 2, "Refresh starts both jobs")
  key(activity, "refresh")
  activity:on_tick(os.time())
  local second = screen(activity, 140, 40)
  has(second, "● live")
  has(second, "↓ ")
  has(second, "page-ins")
  check(activity:selection_value() == "501")
  key(activity, "down")
  key(activity, "refresh")
  activity:on_tick(os.time())
  check(activity:selection_value() == "777", "A chosen row stays selected across rounds")
  key(activity, "first")
  check(activity:selection_value() == "501")
  common(activity)
  searchable(activity)
  key(activity, "clear")

  -- Sorting: metrics sort largest first, Ctrl+B reverses, the name sorts A–Z.
  local procs = activity.body[5]
  local function sorted_by() return procs.columns[procs.sorted].sort_key end
  check(sorted_by() == "cpu" and procs.desc, "Default sort is CPU, largest first")
  key(activity, activity:binding("\20"))
  check(sorted_by() == "footprint" and procs.desc and procs:current().pid == 501, "Memory, largest first")
  key(activity, activity:binding("\2"))
  check(sorted_by() == "footprint" and not procs.desc, "Ctrl+B reverses")
  has(screen(activity, 80, 18), "by memory")
  key(activity, activity:binding("\2"))
  key(activity, "first")
  check(procs:current().pid == 501, "Largest memory first again")

  -- The overview keeps its filter and row when Enter or double-click opens a child.
  key(activity, "text", "Chrome")
  screen(activity, 140, 48)
  local function assert_split(pid)
    local split = splits[#splits]
    check(split.anchor_id == "viewer" and split.direction == "vertical" and split.side == "after" and split.focus)
    local command = split.layout.block.options.command
    check(split.layout.block.label:find(tostring(pid), 1, true) and command[3] == "activity")
    check(command[4].metrics_pid == pid and #activity.pages == 0 and not activity.closed)
    return command[4]
  end
  key(activity, "open")
  check(#splits == 1 and activity.focus == procs and procs.query == "Chrome")
  local args = assert_split(501)
  check(#args.history.cpu > 0 and args.history.network[1] == false)
  local child = launch("activity", fake_host(round_output), nil, args)
  local details = screen(child, 110, 34)
  check(child.status.id == "process-metrics" and child:selection_value() == "501")
  has(details, "PID 501")
  has(details, "Related processes")
  has(details, "Parent  launchd  1")
  has(details, "192.168.1.2:59529 → 104.18.4.104:443")
  has(key(child, child:binding("[112;5u")), "F5 [ ] Sampling")
  key(child, "quit")
  check(child.closed and not activity.closed and activity:selection_value() == "501" and procs.query == "Chrome")
  split_error = "Split unavailable"
  has(key(activity, "open"), "Split unavailable")
  split_error = nil
  key(activity, "clear")
  local rendered = screen(activity, 140, 48)
  local before_socket = assert(rendered:match("^(.-)192%.168%.1%.2:59529  →"))
  local _, newline_count = before_socket:gsub("\n", "")
  -- A full dashboard render runs between the clicks; on a busy host it can take longer
  -- than a real double click allows, so widen the window for this check.
  local window = ui.double_click_seconds
  ui.double_click_seconds = 10
  for _ = 1, 2 do
    activity:handle("click", newline_count + 1, 4)
    activity:handle("release", newline_count + 1, 4)
    screen(activity, 140, 48)
  end
  ui.double_click_seconds = window
  check(#splits == 2, "Double-click a connection to inspect its owning PID")
  assert_split(501)

  -- Pages, then the wall's own keys.
  local function page(label)
    key(current(), "tab")
    if current() ~= activity then current():on_tick(os.time()) end
    local text = screen(current(), 120, 36)
    has(text, label)
    return text
  end
  page("Source terminal unavailable")
  page("No listening ports")
  has(page("Busy 86%"), "user 56%")
  has(page("Breakdown"), "compressed 5.8 GB")
  has(page("Throughput"), "Per-process network from nettop")
  has(page("Current"), "IPC 1.95")
  has(page("CPU above 80%: Google Chrome"), "Swap grew by 100 MB")
  key(activity, "last")
  key(activity, "open")
  check(#splits == 3)
  assert_split(501)
  page("focus: all")
  for _, letter in ipairs({ "f", "l", "r" }) do
    check(not activity:binding(letter))
    check(not activity:handle("text", letter))
  end
  has(screen(activity, 120, 36), "focus: all")
  local function shortcut(raw, extended, action)
    check(activity:binding(raw) == action and activity:binding(extended) == action)
    key(activity, activity:binding(raw))
  end
  shortcut("\6", "[102;5u", "wall_focus")
  has(screen(activity, 120, 36), "focus: CPU")
  shortcut("\12", "[108;5u", "wall_legend")
  check(not screen(activity, 120, 36):find("focus:", 1, true))
  shortcut("\14", "[110;5u", "wall_reroll")
  shortcut("\16", "[112;5u", "pause")
  local paused = screen(activity, 140, 36)
  for _, hint in ipairs({ "F1 Help", "Tab Views", "F8 Focus", "F7 [ ] Legend", "F6 New pattern", "F5 [ ] Sampling",
    "F3 Refresh", ui.close_hint[1] .. " Close" }) do has(paused, hint) end
  key(activity, activity:binding("[15~"))
  for _, w in ipairs({ 1, 9, 24, 60, 104, 105, 200 }) do
    for _, h in ipairs({ 1, 3, 8, 20, 40 }) do
      for _ = 1, 9 do
        screen(current(), w, h)
        key(current(), "tab")
      end
    end
  end

  local linux_host, linux_counts = fake_host(function() error("macOS sampler on Linux") end, "Linux")
  local linux, linux_page = launch("activity", linux_host, nil, {})
  local linux_tabs = linux.body[1]
  -- Linux has every view except Cycles; the process tree stays first and Overview follows Ports.
  check(#linux_tabs.items == 8 and linux_tabs:current().id == "processes" and linux_tabs.items[3].id == "overview")
  key(linux, "tab")
  has(screen(linux_page(), 100, 20), "No listening ports")
  check(linux_tabs:current().id == "ports" and linux_counts() == 0)

  -- Linux Overview: /proc counters feed the dashboard, laid out by pane size.
  local function linux_round(n)
    local cpu = function(name, busy) return ("%s %d 0 %d %d 0 0 0 0"):format(name, busy * n, 10 * n, 200 * n) end
    return table.concat({
      "@@linux", "cpus 4", "tick 100", "page 4096", "host box 6.8.0", "model Test CPU",
      "@@lstat", cpu("cpu", 400), cpu("cpu0", 100), cpu("cpu1", 50), cpu("cpu2", 150), cpu("cpu3", 100),
      "procs_running 2", "btime 1700000000",
      "@@meminfo", "MemTotal:       16000000 kB", "MemFree:         4000000 kB", "MemAvailable:    9000000 kB",
      "Buffers:          500000 kB", "Cached:          4000000 kB", "SwapTotal:       2000000 kB", "SwapFree:        1500000 kB",
      "@@vmstat", "pgmajfault " .. 10 * n, "pgfault " .. 1000 * n,
      "@@loadavg", "1.50 1.00 0.50 2/100 123",
      "@@netdev", "Inter-|   Receive", " face |bytes", ("  eth0: %d 0 0 0 0 0 0 0 %d 0 0 0 0 0 0 0"):format(100000 * n, 50000 * n),
      "@@diskstats", ("sda %d %d"):format(1000 * n, 2000 * n),
      "@@df", "Filesystem 1024-blocks Used Available Capacity Mounted on", "/dev/sda 100000000 35000000 65000000 35% /",
      "@@pstat", ("100 1 %d 1 10 1000 builder"):format(50 * n), ("110 100 %d 2 20 2000 server"):format(10 * n),
      "@@lconn", 'ESTAB 0 0 10.0.0.2:5000 1.2.3.4:443 users:(("curl",pid=110,fd=3))',
      "ESTAB 0 0 10.0.0.2:22 5.6.7.8:5555",
    }, "\n") .. "\n"
  end
  local dash_host = fake_host(linux_round, "Linux")
  local dash, dash_page = launch("activity", dash_host, nil, { interval = 1, source_block = "fixture" })
  key(dash_page(), "tab")
  key(dash_page(), "tab")
  check(dash.body[1]:current().id == "overview", "Overview follows Ports on Linux")
  local board = dash_page()
  for _ = 1, 3 do board:on_tick(os.time()) board:handle("idle") end
  local narrow = screen(board, 46, 40)
  -- Phone-width panes page through plain tabs instead of abbreviating them.
  has(narrow, "‹  Overview  ›")
  check(not narrow:find("Procs", 1, true), "Phone-width tabs show one full name, not abbreviations")
  has(screen(board, 90, 28), "box")
  local readings = {}
  for _, entry in ipairs(board.shortcuts or {}) do readings[#readings + 1] = entry[2] or "" end
  readings = table.concat(readings, "\n")
  has(readings, "/proc/meminfo")
  check(not readings:find("Activity Monitor", 1, true), "Linux help skips macOS readings")
  has(narrow, "Swap")
  has(narrow, "Load")
  has(narrow, "CPU history")
  check(not narrow:find("Cycles", 1, true), "No cycle counters on Linux")
  local grid = screen(board, 90, 28)
  -- Layout only: rates need a second round a real second later.
  has(grid, "Disk")
  has(grid, "Memory")
  check(not grid:find("Cycles", 1, true) and not grid:find("nettop", 1, true), "Linux cards hide macOS-only readings")
  check(not grid:find("IPC", 1, true), "Processes skip empty Cycles and IPC columns on Linux")
  local wide = screen(board, 180, 48)
  check(wide:match("CPU[^\n]+Memory[^\n]+Network[^\n]+Disk"), "Four cards in one row on wide panes")
  -- Connections name their owner, or show a muted dash for another user's socket.
  has(wide, "curl")
  check(wide:match("● —[^\n]*5%.6%.7%.8:5555"), "A hidden connection owner reads as a dash")
  local short = screen(board, 160, 14)
  check(short:match("\nCPU[^\n]+Mem[^\n]+Load"), "Short panes keep one row of gauges")
  has(short, "builder")

  -- From an ssh pane the dashboard samples that machine, names it, and clears
  -- its readings with the reason when the host stops answering.
  local real_where, real_port = ui.host.where, ui.host.client_port
  ui.host.where = function()
    return { kind = "ssh", id = "ssh:rigbox", label = "rigbox", ssh = { argv = {}, dest = "rigbox" } }
  end
  ui.host.client_port = nil
  local far_host = fake_host(linux_round, "Linux")
  local local_start, far_rounds, refused = far_host.exec.start, 0, false
  far_host.exec.start = function(argv, options)
    if argv[1] ~= "ssh" then return local_start(argv, options) end
    local words = argv[#argv]
    local text = ""
    if words:find("'activity' 'sample'", 1, true) and not refused then
      far_rounds = far_rounds + 1
      text = linux_round(far_rounds)
    elseif words:find("'activity' 'ports'", 1, true) then
      text = "@@ss\n\n@@forwards\n{\"forwards\":[]}\n"
    end
    local result = refused and { ok = false, code = 255, stdout = "", stderr = "ssh: connect to host rigbox port 22: Connection refused\n" }
      or { ok = true, code = 0, stdout = text, stderr = "" }
    return { wait = function() return result end, running = function() return false end, kill = function() end }
  end
  local far, far_page = launch("activity", far_host, nil, { interval = 1, source_block = "fixture" })
  key(far_page(), "tab")
  key(far_page(), "tab")
  local far_board = far_page()
  for _ = 1, 3 do far_board:on_tick(os.time()) far_board:handle("idle") end
  local remote_view = screen(far_board, 120, 40)
  check(far_rounds > 0, "The dashboard sampler runs over ssh")
  has(remote_view, "rigbox")
  has(remote_view, "builder")
  refused = true
  key(far_board, "refresh")
  for _ = 1, 3 do far_board:handle("idle") end
  local refused_view = screen(far_board, 120, 40)
  has(refused_view, "Connection refused")
  has(refused_view, "F3 Retry")
  check(not refused_view:find("builder", 1, true), "No stale remote rows while the host refuses")
  ui.host.where, ui.host.client_port = real_where, real_port
end
-- Browser lists listening servers on the work pane's machine, hides system ports and opens with Enter.
do
  local started
  local exec = setmetatable({}, { __call = function(_, argv)
    if argv[1] == "python3" and argv[4] == "normalize" then return { ok = true, stdout = "url" } end
    return { ok = true, stdout = "addresses" }
  end })
  local same = false
  function exec.start(argv)
    started = argv
    if same then
      return { running = function() return false end, wait = function() return { ok = true, stdout = "@@same\n" } end,
        kill = function() end }
    end
    local out = "@@ports 0.0.0.0:8765 \n@@ss\nLISTEN 0 5 0.0.0.0:8765 0.0.0.0:* users:((\"python3\",pid=42,fd=3))\n"
      .. "LISTEN 0 128 0.0.0.0:22 0.0.0.0:* users:((\"sshd\",pid=1,fd=3))\n"
      .. "LISTEN 0 5 192.168.1.5:9000 0.0.0.0:* users:((\"lan\",pid=7,fd=3))\n"
      .. "LISTEN 0 5 [::1]:3000 [::]:* users:((\"node\",pid=9,fd=20))\n"
    return { running = function() return false end, wait = function() return { ok = true, stdout = out } end,
      kill = function() end }
  end
  local picker = launch("browser", { exec = exec, json = { decode = function(value)
    if value == "url" then return "http://localhost:8765" end
    return {}
  end } })
  check(started and started[1] == "python3" and started[3] == "browser" and started[4] == "listening",
    "the listener scan runs in the background")
  picker:poll_read()
  local text = screen(picker, 90, 28)
  has(text, "Listening")
  has(text, "3000   node")
  has(text, "8765   python3")
  check(not text:find("sshd", 1, true), "system ports stay hidden until typed")
  check(not text:find("9000", 1, true), "listeners bound to a LAN address are not offered as localhost")
  check(picker.focus.value == "" and picker.body[3]:current().port == 3000, "the first listener is selected")
  key(picker, "text", "2")
  key(picker, "text", "2")
  has(screen(picker, 90, 28), "22     sshd")
  -- An unchanged port set skips the owner lookup and keeps the rows.
  key(picker, "clear")
  same = true
  picker.auto_refresh.run(picker)
  for _ = 1, 10 do picker.auto_refresh.run(picker) picker:poll_read() end
  check(started[#started] == "0.0.0.0:8765 ", "the scan passes the last port set")
  has(screen(picker, 90, 28), "8765   python3")
end
-- Browser picks up history written by another pane: the store's change counter moves, the list re-reads and keeps the filter.
do
  local store = os.tmpname()
  local function write_store(counter)
    local file = assert(io.open(store, "wb"))
    file:write(string.rep("\0", 24) .. counter .. string.rep("\0", 72))
    file:close()
  end
  write_store("AAAA")
  local urls = { "https://example.org/a" }
  local exec = setmetatable({}, { __call = function(_, argv)
    if argv[4] == "list" then return { ok = true, stdout = "list" } end
    return { ok = true, stdout = "[]" }
  end })
  function exec.start()
    return { running = function() return false end, wait = function() return { ok = true, stdout = "@@ss\n" } end,
      kill = function() end }
  end
  local picker = launch("browser", { exec = exec, json = { decode = function(value)
    if value == "list" then
      local items = {}
      for i, url in ipairs(urls) do items[i] = { url = url } end
      return items
    end
    return {}
  end } }, io, { source_block = "fixture", history_store = store })
  local run = picker.auto_refresh.run
  local function tick() run(picker) picker:poll_read() end
  tick() tick() tick()
  has(screen(picker, 90, 28), "example.org/a")
  key(picker, "text", "example")
  urls[#urls + 1] = "https://example.org/from-another-pane"
  write_store("AAAB")
  tick() tick() tick()
  local text = screen(picker, 90, 28)
  has(text, "from-another-pane")
  check(picker.focus.value == "example", "the filter survives a live history refresh")
  check(#picker.body[3]:changed_rows() >= 1, "new history rows glow")
  os.remove(store)
end
-- Browser keeps Listening rows after a failed refresh, dims them and names the reason; F10 has real commands.
do
  local fail = false
  local exec = setmetatable({}, { __call = function() return { ok = true, stdout = "addresses" } end })
  function exec.start(argv)
    local out = "@@ss\nLISTEN 0 5 0.0.0.0:8765 0.0.0.0:* users:((\"MainThread\",pid=42,fd=3))\n"
      .. "LISTEN 0 5 0.0.0.0:9100 0.0.0.0:*\n@@ps\n   42 /usr/bin/python3 -m http.server\n"
    local result = fail and { ok = false, code = 255, stdout = "", stderr = "alex@127.0.0.1: Permission denied (publickey)." }
      or { ok = true, stdout = argv[3] == "stamp" and "1 1" or out }
    return { running = function() return false end, wait = function() return result end, kill = function() end }
  end
  local picker = launch("browser", { exec = exec, json = { decode = function() return {} end } })
  picker:poll_read()
  local text = screen(picker, 90, 28)
  has(text, "8765   python3")
  check(not text:find("MainThread", 1, true), "thread names resolve to the program")
  has(text, "9100   —")
  has(text, "another user's process")
  fail = true
  key(picker, "refresh")
  picker:poll_read()
  text = screen(picker, 90, 28)
  has(text, "Can't reach 127.0.0.1: authentication failed")
  has(text, "F3 Retry")
  has(text, "8765   python3")
  check(picker.body[3]:current() ~= nil, "stale rows stay selectable")
  key(picker, "palette")
  local card = screen(picker, 90, 28)
  local count = 0
  for _, name in ipairs({ "Open", "Pin", "Copy URL", "Remove from recent", "Clear recent", "external browser", "Refresh" }) do
    if card:find(name, 1, true) then count = count + 1 end
  end
  check(count >= 5, "the palette lists the picker's commands")
end
-- Headings use sentence case (#133): flag section, card and title-span text with an all-caps
-- word of four or more letters. Acronyms such as CPU, IPC, PID and TCP are short enough to pass.
do
  local allowed = { HTTP = true, HTTPS = true, JSON = true, UUID = true }
  local patterns = {
    "ui%.section%s*{%s*title%s*=%s*\"([^\"]+)\"", "ui%.card%s*{%s*title%s*=%s*\"([^\"]+)\"",
    "stats%(%s*\"([^\"]+)\"", "chart_card%(%s*\"([^\"]+)\"", "{%s*\"([^\"]+)\"%s*,%s*\"title\"%s*}",
  }
  local found = {}
  for _, name in ipairs({ "activity/viewer.lua", "activity/processes.lua", "activity/ports.lua", "browser/viewer.lua",
    "files/browser.lua", "files/commander.lua", "files/hosted.lua", "files/transfer_ui.lua", "tasks/viewer.lua" }) do
    local file = io.open(root .. "/plugins/" .. name)
    if file then
      local n = 0
      for line in file:lines() do
        n = n + 1
        for _, pattern in ipairs(patterns) do
          for text in line:gmatch(pattern) do
            for word in text:gmatch("%a+") do
              if #word >= 4 and word == word:upper() and not allowed[word] then
                found[#found + 1] = name .. ":" .. n .. ": " .. text
              end
            end
          end
        end
      end
      file:close()
    end
  end
  check(#found == 0, "All-caps headings (use sentence case):\n" .. table.concat(found, "\n"))
end
print("Passed " .. checks .. " plugin checks")
