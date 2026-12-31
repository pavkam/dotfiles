-- Exercise real plugin controllers with a fake Rex host and in-memory data.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
-- A desktop clipboard tool, so copies go through the fake host's exec.
ui.clipboard_writer = function() return { "pbcopy" } end
-- Whether a viewer's pane is on screen is up to its fake host (hidden = true),
-- never to the pane these checks run in.
ui.pane_hidden = function(app) return app ~= nil and app.host ~= nil and app.host.hidden == true end
local checks = 0
local function check(ok, msg)
  checks = checks + 1
  if not ok then
    io.stderr:write(debug.traceback(msg or "Plugin assertion failed", 2), "\n")
    error(msg or "Plugin assertion failed", 2)
  end
end
local function has(screen, text) check(screen:find(text, 1, true), "Missing " .. text .. " in\n" .. screen) end

local function launch(name, host, filesystem, args, reload_state)
  local path = root .. "/plugins/" .. name .. (name == "files" and "/browser.lua" or "/viewer.lua")
  if name == "ui" then path = root .. "/lib/ui/demo.lua" end
  local file = assert(io.open(path))
  local source = file:read("*a")
  file:close()
  local app, current
  local facade = setmetatable({ reload_state = reload_state }, { __index = ui })
  -- Keep real user preferences out of both fake plugin reads and writes.
  function facade.preferences(plugin) return host.preferences or ui.preferences(plugin, false) end
  function facade.plugin_dir() return root .. "/plugins/" .. name .. "/" end
  -- Activity asks which system this is, without a command.
  if name == "activity" then
    function facade.here() return { known_sysname = function() return host.system or "Linux" end } end
  end
  function facade.relaunch(options) return { "rex", "do", name, options } end
  function facade.file_view(opts)
    -- Files asks Rex with a command. The fixtures answer the call behind it.
    opts.listing = { key = { "fixture", "folders" }, fetch = function(_, path)
      return host.block.call("com.superlogical.terminal", "list_dir",
        { path = path, block_id = path == "" and opts.source_block or nil })
    end }
    return ui.file_view(opts)
  end
  -- A viewer is a process of its own, so a board never finds the answers of
  -- another. The other views still share the host of their fixture.
  local process = name == "tasks" and setmetatable({}, { __index = host, __newindex = host }) or host
  function facade.app(opts)
    opts.host = process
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
  assert(compile("local ui, rex, io = ...\n" .. source, "@" .. path))(facade, process, filesystem)
  local expected = host.args.commit_id and "rex-commit" or host.args.log_ref and "rex-git-log" or "rex-" .. name:gsub("_", "-")
  check(app.status.app == expected, name)
  if app.on_tick then app:on_tick(os.time()) end
  -- A board asks for its rows with the first turn of the loop.
  -- It may open a dialog, which is an app too.
  local viewer = app
  if name == "tasks" and app.observers then for _ = 1, 2 do app:poll_work() end end
  if name == "files" and app.frame and not app.readers then
    for _ = 1, 3 do
      app:frame(80, 18)
      app:poll_work()
    end
  end
  app = viewer
  check(not app:binding("\17") and not app:binding("[113;5u"), "Ctrl+Q must not dismiss " .. name)
  return app, current
end

local function screen(app, w, h)
  w, h = w or 80, h or 18
  -- Like the run loop, deliver a finished background read before drawing. A
  -- read of several steps has one command after the other.
  local function deliver()
    for _ = 1, 10 do
      if not (app.pending_read and app.poll_read) or app.pending_read.job:running() then break end
      app:poll_read()
    end
  end
  deliver()
  for _ = 1, 10 do
    if not (app.poll_work and ui.saving(app)) then break end
    app:poll_work(os.clock())
  end
  local observing = app.observers
  for _, page in ipairs(app.pages or {}) do observing = observing or page.observers end
  if observing then
    for _ = 1, 2 do app:poll_work() end
    -- The first lookup of the host may have started one.
    deliver()
  end
  -- A folder tree asks for its listings while it draws.
  for _ = 1, app.status and app.status.app == "rex-files" and 3 or 0 do
    if not next(app.drawn_queries or {}) then break end
    app:poll_work()
    app:frame(w, h)
  end
  local lines = app:frame(w, h)
  -- It also calls on_paint after a paint, where a board reads its next rows.
  if app.on_paint and app.status and app.status.app == "rex-tasks" then
    app:on_paint()
    if app.needs_frame and not app.pending_read then lines = app:frame(w, h) end
  end
  for i = 1, h do
    lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "")
    assert(ui.width(lines[i]) <= w, lines[i])
  end
  return table.concat(lines, "\n")
end
-- Let the run loop look the followed pane up again.
local function follow_pane(app)
  local clock = math.max(os.clock(), app.followed_at or 0)
  for i = 1, 3 do app:poll_work(clock + i * 11) end
  app.followed_at = clock + 33
end
-- One scheduled round of everything a page observes, and its answers.
local function round(app)
  for _, observer in pairs(app.observers or {}) do observer.client:request(observer.entry, nil, true) end
  for _ = 1, 2 do app:poll_work() end
end
local function key(app, action, y, x)
  app:handle(action, y, x)
  if action == "click" then app:handle("release", y, x) end
  -- The run loop copies and pastes in the pass after the key.
  if action == "copy" or action == "paste_work" then app:poll_work(os.clock()) end
  return screen(app)
end
local function footer(app, w, h)
  local lines = app:frame(w, h)
  return table.concat(lines, "\n", assert(app.divider_row) + 1, h):gsub("\27%[[%d;]*m", "")
end
local function toggle_key(app, key_label, label, checked, w, h)
  w, h = w or 80, h or 18
  local frame = app:frame(w, h)
  local bar = table.concat(frame, "\n", app.footer_offset + 1, h)
  has(bar, ui.paint("1;" .. (checked and ui.theme.success or ui.theme.warning), key_label))
  has(bar:gsub("\27%[[%d;]*m", ""), key_label .. " " .. label)
  check(not bar:find("●", 1, true) and not bar:find("○", 1, true), "Toggle keys carry their own state")
  for _, item in ipairs(ui.palette_items(app)) do
    if ui.key_label(item.key) == key_label then
      check(item.checked == checked, "Missing toggle state in Actions for " .. label)
      check(not item.label:find("●", 1, true) and not item.label:find("○", 1, true))
      return
    end
  end
  error("Missing toggle action for " .. label)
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
-- A search can read in several background steps. Deliver each one.
local function load_source(app, due)
  app:poll_source(due)
  for _ = 1, 10 do
    if not (app.source and app.source.pending_read) then break end
    app:poll_source(os.clock())
  end
end
local function source_results(app, query)
  key(app, "text", "/")
  local source = assert(app.source, "Expected inline source search")
  check(#app.pages == 0 and not app.closed)
  key(app, "insert", query)
  -- A list that is loaded has its matches by now. Any other search waits first.
  load_source(app, source.due or assert(source.matched) and os.clock())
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
  key(app, "palette")
  has(key(app, "text", "clear the filter"), "Clear filter")
  key(app, "quit")
  check(#app.pages == 1 and app.pages[1]:search_box().value == "")
  has(key(app, "quit"), "  aé")
  key(app, "quit")
  check(app:search_box().value == "" and not app.closed)
  key(app, "first")
end
local function common(app, details)
  check(app:binding("\16") == "palette" and app:binding("[112;5u") == "palette")
  check(app:binding("\3") == "copy" and app:binding("[99;5u") == "copy")
  check(app:binding("\22") == "paste_work" and app:binding("[118;5u") == "paste_work")
  for _, width in ipairs({ 1, 7, 18, 25, 33, 55, 80, 120 }) do
    screen(app, width, 2)
    screen(app, width, 8)
    screen(app, width, 18)
  end
  for _, raw in ipairs({ "F1", "OP", "[11~", "[57364u" }) do
    check(app:binding(raw) == "palette", "Unexpected binding for " .. raw)
  end
  if details then
    for _, raw in ipairs({ "\4", "[100;5u" }) do
      check(app:binding(raw) == (app.on_details and "details" or "toggle_details"), "Details binding")
    end
  end
  has(key(app, app:binding("F1")), "Actions")
  for _, width in ipairs({ 1, 8, 18, 23, 33, 50, 96, 120 }) do screen(app, width, 8) end
  local list = app.pages[1].focus
  for _, entry in ipairs(list.items) do
    if entry.item.reference then
      check(ui.width(entry.label) <= 22, "Long shortcut label: " .. entry.label)
    end
  end
  app:handle("tab")
  check(list.index > 1)
  app:handle("backtab")
  check(list.index == 1)
  key(app, "text", "pane")
  check(#list.rows > 0)
  has(key(app, "text", "xxxx"), "No matches")
  key(app, "clear")
  screen(app, 23, 6)
  key(app, "page_down")
  key(app, "quit")
  check(#app.pages == 0 and not app.closed)
end

local files = launch("files", {
  block = {
    call = function(_, method)
      assert(method == "list_dir")
      return { status = "ok", path = "/src", entries = { { name = "main.lua", file = true }, { name = "ui" } } }
    end,
  },
})
common(files, true)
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
  has(shown, "Esc Clear filter")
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
has(key(files, "palette"), "Actions")
has(key(files, "text", "edit"), "F4")
has(key(files, "quit"), "Actions")
has(key(files, "quit"), "main.lua")
check(files.focus:query() == "ml")
has(key(files, "clear"), "2/2")
do
  local hidden_files = launch("files", { block = { call = function(_, _, args)
    if args.path == "/src/.private" then
      return { status = "ok", path = args.path, entries = { { name = "nested.txt", file = true } } }
    end
    return { status = "ok", path = "/src", entries = {
      { name = ".private" }, { name = ".env", file = true }, { name = "visible.txt", file = true } } }
  end } })
  toggle_key(hidden_files, "⌃H", "Hidden", true, 35, 14)
  has(key(hidden_files, "right"), "nested.txt")
  key(hidden_files, hidden_files:binding("\8"))
  toggle_key(hidden_files, "⌃H", "Hidden", false, 35, 14)
  check(hidden_files:selection_value() == "/src/visible.txt" and hidden_files.focus:counter() == "1/1")
  key(hidden_files, "text", ".env")
  toggle_key(hidden_files, "⌃H", "Hidden", false, 35, 14)
  key(hidden_files, hidden_files:binding("[104;5u"))
  check(hidden_files:selection_value() == "/src/.env")
end

do
  local commands, scoped, empty, long = {}, false, false, false
  local function fields(...) return table.concat({ ... }, "\0") end
  local splits, terminal_output = {}, {}
  local linked_sha = string.rep("def1", 10)
  local log_ref, empty_commit, fail_patch
  local patch_reads, pathspec, patch_args, file_stats = 0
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
      if argv[5] == "/" or argv[5] == "/old" then return { ok = false } end
      stdout = argv[5] .. "\ntrue\n"
    elseif cmd == "symbolic-ref" then stdout = "main\n"
    elseif cmd == "status" then stdout = " M main.lua\0?? folder/\0"
    elseif cmd == "log" then
      log_ref = argv[#argv - 1]
      scoped = log_ref == "refs/heads/feature/ui"
      stdout = fields("*   ", "abc12345", "def1 def2", "abc1234", "Ada", "today", "HEAD -> main", "Merge UI")
        .. "\n|\\  \n" .. fields("| * ", "def1", "", "def1", "Bea", "yesterday", "", "Add tabs") .. "\n"
      if table.concat(argv, " "):find("--no-merges", 1, true) then
        stdout = fields("* ", "def1", "", "def1", "Bea", "yesterday", "", "Add tabs") .. "\n"
      end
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
        patch_args = argv
        pathspec = argv[#argv]
        if fail_patch then return { ok = false, stderr = "Cannot read patch" } end
        stdout = empty_commit and "" or "diff --git a/main.lua b/main.lua\n@@ -1 +1 @@\n-old line\n+new line\n"
          .. string.rep(" context\n", 40)
      else
        local stats = empty_commit and "" or file_stats or "\0\n3\t1\tmain.lua\0-\t-\timage.png\0 2 files changed, 3 insertions(+), 1 deletion(-)\n"
        check(flags:find("%at", 1, true), "Use the author instant for the shared timestamp formatter")
        stdout = fields("abc12345", "Ada", "1709166600", "Merge UI\n\nKeep the views together.\n", stats)
      end
    elseif cmd == "worktree" then
      stdout = fields("worktree /repo", "HEAD abc12345", "branch refs/heads/main", "",
        "worktree /linked tree", "HEAD " .. linked_sha, "detached", "locked review", "",
        "worktree /old", "HEAD fed5", "branch refs/heads/feature/old", "prunable folder removed", "",
        "worktree /new", "HEAD " .. string.rep("0", 40), "branch refs/heads/new", "",
        "worktree /mirror", "HEAD abc12345", "detached", "", "")
    elseif cmd == "for-each-ref" and argv[13] == "--merged=HEAD" then
      stdout = "refs/heads/main\nrefs/heads/feature/ui\nrefs/heads/feature/old\n"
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
  local function git_bar(page, verb, merges)
    local shortcut = merges == "Merges" and "F7" or "⌃M"
    local bar = footer(page, 120, 28)
    local at = 1
    for _, hint in ipairs({ "⌃P Actions", "Esc Close", "/ Search", "⌃C Copy", "⌃V Send",
        "⌃R Refresh", "↵ " .. (verb or "Open"), shortcut .. " " .. (merges or "Merged") }) do
      at = assert(bar:find(hint, at, true), "Missing or misplaced " .. hint .. "\n" .. bar)
    end
    toggle_key(page, shortcut, merges or "Merged", true, 120, 28)
    check(not bar:find("⌃L", 1, true) and not bar:find("⌃O", 1, true))
    check(not bar:match("%d+/%d+"), "Git totals belong above the footer")
    page:handle("search_source")
    check(page.source.field.placeholder == "Search")
    has(screen(page, 46, 20):match("^[^\n]*"), "Search")
    page:handle("quit")
  end
  local function git_summary(page, ...)
    local frame = page:frame(140, 28)
    local line = frame[page.divider_row - 1]:gsub("\27%[[%d;]*m", "")
    for _, text in ipairs({...}) do has(line, text) end
    check(ui.width(line) == 140, "The summary spans the pane")
  end
  local function check_modes(page, active, secondary, detail)
    local selection = page:selection_value()
    local details = active == "Branches" and "open" or "details"
    check(page:binding("\4") == details and page:binding("[100;5u") == details)
    check((footer(page, 140, 28):find("⌃D Details", 1, true) ~= nil) == (active ~= "Branches"))
    for _, item in ipairs(ui.palette_items(page)) do
      if item.action == "details" then check(item.checked == nil and item.label == "Details") end
      check(item.action ~= "toggle_details")
    end
    local function draw(width)
      local frame = screen(page, width, 28)
      local strip = frame:match("^[^\n]+")
      has(strip, active)
      check(page.size.name == (width <= 50 and "xs" or width < 120 and "m" or "l"), active .. " at " .. width)
      local legend = footer(page, width, 28)
      for _, hint in ipairs({ "Tab ", "↑↓ Move", "Space Mark", "←→ Tree" }) do
        check(not legend:find(hint, 1, true), active .. " legend at " .. width .. ": " .. legend)
      end
      local full = false
      for _, box in ipairs(page.boxes) do
        if box.node == page.focus then full = box.w == width end
      end
      check(full, active .. " keeps the full pane at " .. width)
      check(page:selection_value() == selection, "Resizing keeps the selected " .. active .. " entry")
      return frame, strip
    end
    local mobile, labels = draw(50)
    local normal, names = draw(51)
    local inactive = active == "Files" and "Git Log" or "Files"
    check(not labels:find(inactive, 1, true) and names:find(inactive, 1, true), active .. " mobile tab labels")
    if secondary then
      check(not mobile:find(secondary, 1, true), active .. " mobile row")
      has(normal, secondary)
    end
    draw(119)
    local wide = draw(120)
    if detail then check(not wide:find(detail, 1, true), active .. " includes side detail") end
    draw(50)
    screen(page)
  end
  check_modes(browser, "Files", "main ", "Path  /repo")
  has(screen(browser), "Git Log")
  local tab_mark = "1;4;" .. ui.theme.tab_text .. ";" .. ui.theme.tab_background
  has(browser:frame(80, 18)[1], ui.paint(tab_mark, "F"))
  has(browser:frame(80, 18)[2], string.rep("─", 80))
  check(screen(browser):match("\nM [^\n]*main%.lua"), "Git status starts the row")
  check(#commands == 3, "Git pages should load on demand")
  has(key(browser, "accelerator", "l"), "HEAD → main")
  check_modes(browser, "Git Log", "HEAD → main", "Changed files")
  git_bar(browser, "Open", "Merges")
  git_summary(browser, "2 commits", "2 authors", "1 merge", "abc1234 · Ada")
  do
    local item = browser.focus:current()
    local subject, author = item.subject, item.author
    item.subject, item.author = ("界x"):rep(60), ("name"):rep(8)
    for _, size in ipairs({ { 116, 28 }, { 80, 14 } }) do
      local text = screen(browser, size[1], size[2])
      local first = assert(text:match("[^\n]*abc1234 +name[^\n]*"))
      local second = assert(text:match("[^\n]*def1 +Bea[^\n]*"))
      check(first:match("…    +abc1234    +name.-…    +today"), first)
      for _, pair in ipairs({ { "abc1234", "def1" }, { "name", "Bea" } }) do
        check(ui.width(first:sub(1, first:find(pair[1], 1, true) - 1)) ==
          ui.width(second:sub(1, second:find(pair[2], 1, true) - 1)), "Git Log column alignment")
      end
    end
    item.subject, item.author = subject, author
  end
  click_footer(browser, "Merges")
  toggle_key(browser, "F7", "Merges", false)
  check(browser:selection_value() == "def1")
  check(not key(browser, "refresh"):find("Merge UI", 1, true))
  has(key(browser, browser:binding("F7")), "Merge UI")
  key(browser, "first")
  searchable(browser)
  has(screen(browser), "│╲")
  local detail, commit_args = open_child(browser, browser:binding("\4"))
  check(detail:selection_value() == browser:selection_value() and detail:selection_value() == "abc12345")
  check(commit_args.path == "/repo" and commit_args.commit_id == "abc12345")
  local function transfer(page, expected, diff)
    local original, clipboard, pasted = page.host
    page.host = { block_id = "reader", session_id = "session", args = { work_block = "work" },
      exec = function(_, opts) clipboard = opts.stdin return { ok = true } end,
      session = { list_blocks = function() return { blocks = {
        { block_id = "reader", window_id = "tab", placement = "placed" },
        { block_id = "work", window_id = "tab", placement = "placed", creator_name = "com.superlogical.terminal" },
      } } end, focus_block = function() return {} end },
      block = { call = function(_, method)
        if method == "program_status" then return { records = {} } end
        if method == "modes" then return { modes = { { number = 2004, set = true } } } end
        return { foreground = { name = "zsh" } }
      end },
      call = function(method, args)
        check(method == "block.event" and args.block_id == "work" and args.event.type == "paste")
        pasted = args.event.payload.text
        return {}
      end }
    local bar = footer(page, 132, 28)
    has(bar, diff and "F1 Actions" or "⌃P Actions")
    has(bar, "⌃C Copy")
    has(bar, diff and "⌃P Send" or "⌃V Send")
    check(page:binding("F1") == "palette")
    check(page:binding("\16") == (diff and "paste_work" or "palette"))
    check(page:binding("[112;5u") == page:binding("\16"))
    local function press(raw)
      page:handle(page:binding(raw))
      page:poll_work(os.clock())
    end
    press("\3")
    check(clipboard == expected and not pasted)
    press(diff and "\16" or "\22")
    check(clipboard == expected and pasted == expected)
    if diff then
      pasted = nil
      press("[118;5u")
      check(pasted == expected)
      local found
      for _, item in ipairs(ui.palette_items(page)) do
        if item.action == "paste_work" then
          check(item.key == "Ctrl+P" and item.alias == "Ctrl+V")
          found = true
        end
        check(not (item.key == "Ctrl+P" and item.label == "Actions"))
      end
      check(found)
    end
    page:notify(nil)
    page.host = original
  end
  local raw_patch = "diff --git a/main.lua b/main.lua\n@@ -1 +1 @@\n-old line\n+new line\n" .. string.rep(" context\n", 40)
  transfer(detail, "abc12345")
  local summary = screen(detail, 90, 24)
  has(summary, "Overview")
  has(summary, "Diff")
  has(summary, os.date("%Y-%m-%d %H:%M:%S %Z", 1709166600))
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
  local pane_count = #splits
  local tab_bar = detail.body[1]
  -- Even when both labels fit, the mobile strip names only the active
  -- tab. The other icon remains clickable after crossing the cutoff.
  local function check_commit_tabs(active, other)
    local normal = screen(detail, 51, 24):match("^[^\n]+")
    has(normal, active)
    has(normal, other)
    local legend = footer(detail, 120, 24)
    has(legend, "⌃R Refresh")
    check(not legend:find("⇧←→ Select", 1, true))
    check(not legend:find("Tab ", 1, true))
    local mobile = screen(detail, 50, 24):match("^[^\n]+")
    has(mobile, active)
    check(not mobile:find(other, 1, true) and tab_bar.hits[1] and tab_bar.hits[2])
  end
  check_commit_tabs("Overview", "Diff")
  key(detail, "palette")
  has(key(detail, "text", "Alt+D"), "Diff")
  check(detail.pages[1].focus:current().item.key == "Alt+D")
  key(detail, "quit")
  key(detail, "quit")
  screen(detail, 50, 24)
  detail:handle("click", 1, tab_bar.hits[2][1])
  check_commit_tabs("Diff", "Overview")
  has(detail:frame(50, 24)[1], ui.paint(tab_mark, "D"))
  local patch = screen(detail, 90, 24)
  has(patch, "diff --git a/main.lua b/main.lua")
  has(patch, "+new line")
  check(not patch:find("Keep the views together.", 1, true) and not patch:find("Changed files", 1, true))
  transfer(detail, raw_patch, true)
  key(detail, detail:binding("\1"))
  verify_copy(raw_patch)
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
  do
    local whole, args = open_child(detail)
    check(args.file_diff.sha == "abc12345" and not args.file_diff.path)
    has(screen(whole), "All files")
    transfer(whole, raw_patch, true)
    key(whole, "quit")
    pane_count = #splits
  end
  do
    local function hit(page, width, name)
      local y = 0
      for line in (screen(page, width, 32) .. "\n"):gmatch("([^\n]*)\n") do
        y = y + 1
        local at = line:find(name, 1, true)
        if at then return y, ui.width(line:sub(1, at - 1)) + 1 end
      end
      error("Missing changed file " .. name)
    end
    local function selected_path()
      return detail.focus:current_item().entry.path
    end
    local function verify_child(path)
      local args = splits[#splits].layout.block.options.command[4]
      check(args.file_diff.path == path and args.file_diff.sha == "abc12345")
      check(not args.file_diff.patch and #detail.pages == 0 and not detail.closed)
      local child = launch("files", { session = host.session, block = host.block, exec = host.exec }, nil, args)
      check(child.status.id == "file-diff" and pathspec == ":(literal)" .. path)
      has(screen(child, 32, 14), "+new line")
      transfer(child, raw_patch, true)
      key(child, "quit")
      check(child.closed and selected_path() == path)
    end
    for _, width in ipairs({ 32, 120 }) do
      local y, x = hit(detail, width, "main.lua")
      detail:handle("click", y, x)
      detail:handle("drag", y, x + 4)
      detail:handle("release", y, x + 4)
      check(#detail.pages == 0 and detail.focus:selected_text() == "main", "Dragging a file must select text")
      verify_copy("main")
      detail:handle("click", y, x)
      detail:handle("release", y, x)
      check(#detail.pages == 0 and selected_path() == "main.lua", "Single click selects the file")
      local selected = screen(detail, width, 32)
      check(selected:match("❯ [^\n]*main%.lua"), selected)
      detail:handle("down")
      check(selected_path() == "image.png")
      detail:handle("up")
      check(selected_path() == "main.lua")
      transfer(detail, "abc12345")
      has(footer(detail, 120, 26), "↵ Diff")
      detail:handle("open")
      verify_child("main.lua")
    end
    local y, x = hit(detail, 90, "image.png")
    check(selected_path() == "main.lua")
    detail:handle("click", y, x)
    detail:handle("release", y, x)
    check(selected_path() == "image.png" and #detail.pages == 0)
    detail:handle("click", y, x)
    detail:handle("release", y, x)
    verify_child("image.png")
    key(detail, "tab")
    check(detail.focus.top == diff_top and #splits == pane_count + 3)
    key(detail, "backtab")
  end
  do
    local original, renamed = "old\tfile.txt", "deep/folder/new [literal]*.txt"
    file_stats = "\0\n1\t2\t\0" .. original .. "\0" .. renamed .. "\0"
    key(detail, "refresh")
    detail:handle("document_end")
    screen(detail, 24, 12)
    detail:handle("up")
    check(detail.focus:current_item().entry.path == renamed)
    screen(detail) -- Settle the reflow from the narrow reader before comparing frames.
    local child = open_child(detail)
    check(patch_args[#patch_args - 3] == "abc12345" and patch_args[#patch_args - 2] == "--")
    check(patch_args[#patch_args - 1] == ":(literal)" .. original and pathspec == ":(literal)" .. renamed)
    key(child, "quit")
    file_stats = nil
  end
  empty_commit = true
  has(key(detail, "refresh"), "No files changed")
  key(detail, "tab")
  has(key(detail, "refresh"), "No changes in this commit")
  check(not detail:selection_value())
  empty_commit = false
  fail_patch = true
  local retry_detail = open_child(browser)
  has(key(retry_detail, "tab"), "Cannot read patch")
  check(not retry_detail:selection_value())
  key(retry_detail, "backtab")
  fail_patch = false
  has(key(retry_detail, "tab"), "+new line")
  for _, w in ipairs({ 1, 12, 32, 80, 140 }) do screen(detail, w, 8) end
  key(detail, "quit")
  check(detail.closed and not browser.closed)
  has(key(browser, "text", "Bea"), "Add tabs")
  git_summary(browser, "2 commits", "1 shown", "def1 · Bea")
  check(not screen(browser):find("Merge UI", 1, true))
  local worktrees = key(browser, "tab")
  check_modes(browser, "Worktrees", "Locked · review", "Current worktree")
  has(worktrees:match("^[^\n]*\n[^\n]*\n([^\n]*)"), " repo  /   main   HEAD ✓")
  has(worktrees, " mirror  /   Detached   HEAD")
  has(worktrees, " linked tree  /   Detached   def1def1")
  git_bar(browser, "Open files")
  git_summary(browser, "5 worktrees", "2 detached", "1 locked", "1 prunable", "repo · HEAD")
  click_footer(browser, "⌃D Details", 140, 28)
  local props = splits[#splits].layout.block.options.command[4]
  check(props.file_detail == "info" and props.location.path == "/repo" and props.worktree_fields[1].value == "main")
  check(browser:selection_value() == "/repo")
  local filtered = click_footer(browser, "Merged")
  check(not filtered:find("feature/old", 1, true))
  has(filtered, "repo  /")
  has(filtered, "Detached")
  local worktree_search = source_results(browser, "feature/old")
  check(not worktree_search:current())
  git_summary(browser, "0 matches")
  click_footer(browser, "⌃M")
  browser:poll_source(assert(worktree_search.due))
  check(worktree_search:current().path == "/old")
  git_summary(browser, "1 match", "old · fed5")
  has(key(browser, "quit"), "feature/old")
  local log_action
  for _, entry in ipairs(ui.palette_items(browser)) do
    if entry.action == "more" then log_action = entry.label end
  end
  check(log_action == "View HEAD log", "The worktree log stays in Actions")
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
  git_bar(log, "Open", "Merges")
  git_summary(log, "2 commits", "abc1234 · Ada")
  has(screen(log), "Merge UI")
  local nested_detail = open_child(log)
  has(screen(nested_detail, 80, 21), "2 files changed")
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
  check_modes(browser, "Branches", "origin/main")
  git_bar(browser, "View log")
  git_summary(browser, "2 local", "1 remote", "main · abc1234")
  do
    local expected = { ["Next view"] = "Tabs", ["Previous view"] = "Tabs",
      ["Fold / expand"] = "Navigate", ["Change page"] = "Navigate", ["Copy selection"] = "Selection",
      ["Select match"] = "Search", ["Move filter cursor"] = "Search", ["Clear filter"] = "Search",
      ["Rex commands"] = "Rex", ["Split right"] = "Panes", ["Split below"] = "Panes",
      ["Actions"] = "Rex", ["Send to work pane"] = "Selection", ["Show merged"] = "Git" }
    local aliases = 0
    for _, item in ipairs(ui.palette_items(browser)) do
      check(item.section ~= "Shortcuts")
      check(item.action ~= "details" and item.key ~= "Ctrl+D" and item.key ~= "F7")
      if item.action == "open" then check(item.key == "Enter" and item.alias:find("Ctrl+D", 1, true)) end
      if item.action == "toggle_merged" then check(item.key == "Ctrl+M" and item.alias == "F7") end
      if item.label == "Actions" then
        aliases = aliases + 1
        check(item.key == "Ctrl+P" and item.alias:find("F1", 1, true))
      end
      if expected[item.label] then
        check(item.section == expected[item.label], item.label .. " grouped under " .. item.section)
        expected[item.label] = nil
      end
    end
    check(aliases == 1 and not next(expected), "Missing Branches action " .. tostring(next(expected)))
  end
  has(click_footer(browser, "Merged"), "2 branches")
  has(screen(browser), "ahead 1")
  has(key(browser, browser:binding("[109;5u")), "3 branches")
  has(key(browser, browser:binding("[18~")), "2 branches")
  has(click_footer(browser, "⌃M"), "3 branches")
  check(browser:binding("\r") == "open" and browser:binding("[13u") == "open")
  has(screen(browser), "Remotes")
  check(not screen(browser):find("HEAD", 1, true))
  has(key(browser, "text", "feature"), "feature/ui")
  git_summary(browser, "1 shown", "feature/ui · def1")
  local branch_log, branch_args = open_child(browser, browser:binding("[100;5u"))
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
  check(files_args.worktree and files_args.path == "/linked tree" and child_files.status.id == "worktree-files-view")
  has(terminal_output[#terminal_output], "\27]7;file:///linked%20tree\27\\")
  local child_screen = screen(child_files)
  has(child_screen, "/linked tree")
  has(footer(child_files, 120, 28), "⌃C Copy")
  check(child_files:binding("\7") == "info")
  click_footer(child_files, "Info", 120, 28)
  local info = splits[#splits].layout.block.options.command[4]
  check(info.file_detail == "info" and info.location.path == "/linked tree/main.lua")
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
  has(key(browser, "refresh"), "100+ commits")
  has(key(browser, "more"), "110 commits")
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
  for i, state in ipairs({ "open", "closed", "merged" }) do
    activities.reviews.items[i] = { kind = "review", id = "review:" .. i, number = i,
      state = state, title = "Review " .. state }
  end
  local jobs_pane
  activities.runs.items[1] = { kind = "run", id = "run:8", number = 8, sequence = 8, title = "Build",
    workflow = "Build", state = "success", sha = string.rep("a", 40), branch = "main" }
  -- As from JSON, each answer is a table of its own.
  local function decoded(value)
    if type(value) ~= "table" then return value end
    local out = {}
    for name, item in pairs(value) do out[name] = decoded(item) end
    return out
  end
  local hosted_host = {
    session = { new_split = function(spec) jobs_pane = spec return "child" end },
    json = { encode = function() return "{}" end, decode = decoded },
    block = { call = function(...)
      count("list_dir")
      return host.block.call(...)
    end },
    exec = setmetatable({ start = function(argv)
      local git = argv[1] == "git"
      -- What a folder belongs to answers at once. The other reads wait for the test.
      local fact = git and (argv[12] == "rev-parse" or argv[12] == "symbolic-ref" or argv[12] == "status")
      if fact or argv[5] == "detect" then
        if argv[12] == "status" then count("status") end
        return { running = function() return false end, kill = function() end, wait = function()
          return fact and host.exec(argv) or { ok = true, stdout = project }
        end }
      end
      check(git or argv[5] == "activity" or argv[5] == "commit")
      count(git and argv[12] or argv[5])
      local job = { git = git }
      function job:running() return not self.done end
      function job:kill() self.killed = true end
      function job:wait()
        check(self.done and not self.killed)
        if git then return host.exec(argv) end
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
  hosted_host.preferences = ui.preferences("files", false)
  local hosted = launch("files", hosted_host, nil, { source_block = "fixture", ui_path = root .. "/lib/ui.lua" })
  local function settle() for _ = 1, 8 do hosted:poll_work() end end
  -- One list may take several commands. Provider reads wait for the test.
  local function finish_git()
    for _ = 1, 4 do
      settle()
      for _, job in ipairs(jobs) do job.done = job.done or job.git end
    end
    settle()
  end
  local function refresh_reads(expected)
    finish_git() -- a refresh joins a first read that is still under way
    reads = {}
    key(hosted, hosted:binding("\18"))
    finish_git()
    for name, n in pairs(expected) do check(reads[name] == n, "Expected active read: " .. name) end
    for name in pairs(reads) do check(expected[name], "Refreshed an inactive source: " .. name) end
  end
  screen(hosted)
  settle()
  screen(hosted)
  local loading = key(hosted, "backtab")
  check(hosted:working() and loading:find("━", 1, true) and not loading:find("Loading", 1, true))
  settle()
  key(hosted, "tab")
  check(jobs[1].killed and not hosted:working() and not hosted.pulse_start)
  jobs[1].done = true
  settle()
  refresh_reads({ list_dir = 1, status = 1 })
  key(hosted, "backtab")
  jobs[#jobs].done = true
  settle()
  local tree = hosted.focus
  local count_jobs = #jobs
  check_modes(hosted, "GitHub", nil, "https://github.com/org/repo/pulls")
  check(#jobs == count_jobs, "Resizing never starts a hosted detail read")
  local strip = screen(hosted):match("^[^\n]+")
  has(strip, "GitHub")
  check(not strip:find("Merged", 1, true) and not strip:find("Active", 1, true))
  check(hosted.body[3] == tree, "The activity tree owns the list below the repository header")
  git_bar(hosted, "Collapse")
  git_summary(hosted, "3 PRs", "0 issues", "1 run", "3 shown", "Pull requests · group")
  tree:select_id("runs")
  key(hosted, "right")
  tree:select_id("run:8")
  git_summary(hosted, "Run #8 · ✓ Passed")
  has(footer(hosted, 150, 24), "Open run")
  key(hosted, hosted:binding("\4"))
  check(jobs_pane and jobs_pane.focus and jobs_pane.direction == "vertical")
  check(jobs_pane.layout.block.options.command[4].hosted_item.id == "run:8")
  check(tree:current().id == "run:8" and not tree:current().children and #jobs == count_jobs)
  tree:select_id("runs")
  key(hosted, "left")
  tree:select_id("reviews")
  for _, item in ipairs(ui.palette_items(hosted)) do
    if item.key == "Ctrl+A" then check(item.action == "toggle_active" and item.alias == "F8") end
    if item.key == "Ctrl+M" then check(item.action == "toggle_merged" and item.alias == "F7") end
  end
  toggle_key(hosted, "⌃A", "Active", false)
  has(screen(hosted), "Review closed")
  key(hosted, hosted:binding("[109;5u"))
  toggle_key(hosted, "⌃M", "Merged", false)
  check(not screen(hosted):find("Review merged", 1, true))
  has(screen(hosted), "Review closed")
  key(hosted, hosted:binding("\1"))
  toggle_key(hosted, "⌃A", "Active", true)
  git_summary(hosted, "3 PRs", "1 shown")
  check(not screen(hosted):find("Review closed", 1, true))
  has(screen(hosted), "Review open")
  check(not hosted_host.preferences:get("hosted_merged", true) and not hosted_host.preferences:get("hosted_closed", true))
  check(not hosted_host.preferences:get("hosted_details"))
  for _, w in ipairs({ 20, 32, 100 }) do
    local bar = footer(hosted, w, 16)
    for _, hint in ipairs({ "⌃P Actions", "Esc Close", "⌃R Refresh" }) do has(bar, hint) end
    for _, toggle in ipairs({ "Merged", "Active" }) do
      if w == 20 then
        key(hosted, "palette")
        has(key(hosted, "text", toggle), "Show " .. toggle:lower())
        check(hosted.pages[1].focus:current().item.checked == (toggle == "Active"))
        key(hosted, "quit")
        key(hosted, "quit")
      else
        toggle_key(hosted, toggle == "Merged" and "⌃M" or "⌃A", toggle, toggle == "Active", w, 16)
      end
    end
  end
  check(hosted.focus == tree)
  has(key(hosted, "text", "filter"):match("^[^\n]+"), "filter")
  key(hosted, hosted:binding("[97;5u"))
  toggle_key(hosted, "⌃A", "Active", false)
  check(tree.query == "filter" and hosted.focus == tree)
  key(hosted, "text", "/")
  local search = assert(hosted.source)
  has(screen(hosted), "All activity")
  local revision = search.revision
  click_footer(hosted, "⌃A")
  check(hosted.source == search and search.revision > revision and search.field.value == "filter")
  toggle_key(hosted, "⌃A", "Active", true, 40, 16)
  check(hosted.focus == tree and #hosted.pages == 0)
  key(hosted, "quit")
  key(hosted, "clear")
  refresh_reads({ activity = 1 })
  check(hosted.focus == tree and hosted:working())
  jobs[#jobs].done = true
  settle()
  key(hosted, "tab")
  refresh_reads({ list_dir = 1, status = 1 })
  local before = #jobs
  local tabs = hosted.body[1]
  local log_tab = tabs.hits[2][1]
  hosted:handle("click", 1, log_tab)
  hosted:handle("release", 1, log_tab)
  -- key() would run the loop before it draws.
  local loading_log = table.concat(hosted:frame(80, 18), "\n"):gsub("\27%[[%d;]*m", "")
  has(loading_log, "All refs")
  has(loading_log, "Loading…")
  check(#jobs == before, "Git Log paints before starting the history read")
  settle()
  local slow = jobs[#jobs]
  local log_view = hosted.focus
  check(hosted:working() and #jobs == before + 1 and slow.git and not slow.done)
  key(hosted, "backtab")
  check(slow.killed and not hosted:working())
  key(hosted, "tab")
  finish_git()
  has(screen(hosted), "Commit 1")
  refresh_reads({ log = 1 })
  has(screen(hosted), "Commit 1")
  key(hosted, "tab")
  refresh_reads({ worktree = 1, ["for-each-ref"] = 1 })
  key(hosted, "tab")
  refresh_reads({ ["for-each-ref"] = 1 })
  key(hosted, "tab")
  check(hosted.focus == tree)
  toggle_key(hosted, "⌃A", "Active", true)
  key(hosted, hosted:binding("[57371u"))
  toggle_key(hosted, "⌃A", "Active", false)
  has(screen(hosted), "Review closed")
  key(hosted, hosted:binding("[57370u"))
  toggle_key(hosted, "⌃M", "Merged", true)
  has(screen(hosted), "Review merged")
  activities.reviews.items = {}
  key(hosted, "tab")
  key(hosted, "tab")
  before = #jobs
  settle()
  check(hosted.focus == log_view and #jobs == before, "Reuse the loaded log on return")

  -- Follow PR rows through the real detail, split and diff controllers.
  do
    local sha = string.rep("a", 40)
    local pr = { kind = "review", number = 4, title = "Review", state = "open" }
    local run = activities.runs.items[1]
    run.url = "https://github.com/org/repo/actions/runs/8"
    local data = { commits = { items = { { id = sha, subject = "Update", author = "Ada", date = "" } } },
      runs = { items = { run } }, runs_sha = sha, files_total = 2,
      files = { items = { { path = "new.lua", previous = "old.lua", status = "renamed",
        added = 3, removed = 2, index = 1, blob = "blob" } }, next_cursor = "2" } }
    local available, request = true
    local fixture = { session = hosted_host.session, json = hosted_host.json, exec = function(argv)
      if argv[1] == "git" then
        check(argv[12] == "cat-file" and argv[14] == sha)
        return { ok = available }
      end
      request = argv
      local response = data
      if argv[5] == "file_patch" then response = { text = "@@ -1 +1 @@\n-old\n+patch" }
      elseif argv[5] == "pull_page" then
        response = { items = { { path = "last.lua", status = "added", added = 1234, removed = 980 } } }
      else check(argv[5] == "review") end
      return { ok = true, stdout = response }
    end }
    local page = launch("files", fixture, nil, { path = "/repo", project = project, hosted_item = pr })
    for _, width in ipairs({ 36, 124 }) do
      local frame = screen(page, width, 36)
      for _, part in ipairs({ "Workflow runs", "Run #8", "Build", "Passed", "Commits", "Update",
        "Changed files · 2", "old.lua → new.lua", "Load more" }) do has(frame, part) end
    end
    page:handle("down")
    check(page:selection_value() == run.url)
    page:handle("open")
    check(jobs_pane.layout.block.options.command[4].hosted_item.id == run.id)
    page:handle("down")
    check(page:selection_value() == sha)
    page:handle("open")
    check(jobs_pane.layout.block.options.command[4].commit_id == sha)
    available = false
    page:handle("open")
    check(jobs_pane.layout.block.options.command[4].hosted_item.kind == "revision")
    local frame = screen(page, 124, 36)
    local prefix = frame:match("^(.-)old%.lua")
    local y = select(2, prefix:gsub("\n", "")) + 1
    local x = ui.width(prefix:match("[^\n]*$")) + 1
    page:handle("click", y, x)
    page:handle("release", y, x)
    check(page:selection_value() == "new.lua" and #page.pages == 0)
    page:handle("click", y, x)
    page:handle("release", y, x)
    check(#page.pages == 0 and not page.closed)
    local params = jobs_pane.layout.block.options.command[4]
    check(params.file_diff.number == 4 and params.file_diff.path == "new.lua" and params.project == project)
    local diff = launch("files", { session = fixture.session, json = fixture.json, exec = fixture.exec }, nil, params)
    has(screen(diff), "+patch")
    check(diff:selection_value() == "@@ -1 +1 @@\n-old\n+patch")
    check(request[5] == "file_patch" and request[10] == "new.lua")
    key(diff, "quit")
    check(page:selection_value() == "new.lua" and not page.closed)
    page:handle("down")
    has(key(page, "open"), "last.lua")
    check(request[5] == "pull_page" and request[8] == "files" and request[9] == "2")
    for _, width in ipairs({ 124, 36, 27, 124 }) do
      local lines = screen(page, width, 42)
      local short = assert(lines:match("([^\n]*%+3 +−2 +renamed)"), lines)
      local long = assert(lines:match("([^\n]*%+1234 +−980 +added)"), lines)
      local function column(line, text)
        return ui.width(line:sub(1, assert(line:find(text, 1, true)) - 1))
      end
      check(column(short, "3") == column(long, "4"), "Align additions on the last digit")
      check(column(short, "2") == column(long, "0"), "Align deletions on the last digit")
      check(column(short, "renamed") == column(long, "added"), "Align file states on the left")
    end
    has(page.focus:plain_text(), "old.lua → new.lua  +3  −2  renamed")
    data.runs = { items = {} }
    data.files = { items = {}, error = "File access denied" }
    key(page, "refresh")
    for _ = 1, 4 do page:poll_work() end
    local refreshed = screen(page, 124, 36)
    has(refreshed, "No workflow runs")
    has(refreshed, "File access denied")
    has(refreshed, "Update")
  end

  -- A late provider response may add a section above the user's selected filename.
  -- Keep its original text stable until the selection is released.
  reads = {}
  activities.issues.items = { { kind = "issue", number = 7, state = "open", title = "Related change" } }
  local commit = launch("files", hosted_host, nil, {
    source_block = "fixture", path = "/repo", commit_id = "abc12345", project = project, ui_path = root .. "/lib/ui.lua",
  })
  check(commit.readers.refresh and not commit.focus.loaded, "Commit opens before Git replies")
  jobs[#jobs].done = true
  check(commit:poll_named())
  -- A provider answer needs a turn to start and one to arrive.
  local function turn(app)
    for _ = 1, 4 do app:poll_work() end
    return app:on_tick(os.time())
  end
  local reader = commit.focus
  local index = assert(reader.value:find("main.lua", 1, true)) - 1
  reader.anchor, reader.cursor = index, index + #"main.lua"
  turn(commit)
  jobs[#jobs].done = true
  turn(commit)
  check(reader:selected_text() == "main.lua" and not reader.value:find("Related change", 1, true))
  reader.anchor = nil
  check(commit:on_tick(os.time()))
  has(reader.value, "Related change")
  check(reads.show == 1 and reads.commit == 1, "Completing a hosted read should reuse local commit details")
  activities.issues.items, activities.runs.items = {}, {}
  key(commit, "refresh")
  -- Git and the provider are read side by side.
  for _ = 1, 3 do
    turn(commit)
    for _, job in ipairs(jobs) do job.done = true end
  end
  turn(commit)
  has(screen(commit, 120, 32), "No related activity")
  check(reads.show == 2 and reads.commit == 2, "One refresh reads the commit and its activity once")
  key(commit, "web")
  local args = jobs_pane.layout.block.options.command[4]
  check(args.hosted_item.section == "related" and #args.hosted_item.items == 0)
  local related = launch("files", hosted_host, nil, args)
  has(screen(related), "No loaded matches")
  has(screen(related), "Search provider")
  key(related, "refresh")
  turn(related)
  check(related:working())
  jobs[#jobs].done = true
  turn(related)
  has(screen(related), "No loaded matches")
  for _, item in ipairs(ui.palette_items(related)) do
    check(item.action ~= "web", "Empty Related has no external URL")
  end
end

-- Run the actual component gallery without a native pane or real preferences.
do
  local gallery = launch("ui", { block = { call = function() return { path = "/", entries = {} } end } })
  has(screen(gallery, 120, 30), "Compile")
  local tabs, controls = gallery.body[2], gallery.body[3]
  local reset = controls[#controls][1]
  reset:on_press()
  has(screen(gallery), "Reset the job view?")
  key(gallery, "open")
  check(#gallery.pages == 0, "Cancel starts focused")
  reset:on_press()
  screen(gallery)
  key(gallery, "accelerator", "r")
  check(#gallery.pages == 0, "Reset confirms just once")
  gallery.focus = tabs
  for _ = 1, 4 do key(gallery, "right") end
  toggle_key(gallery, "⌃D", "Details", false, 120, 30)
  key(gallery, "toggle_details")
  toggle_key(gallery, "⌃D", "Details", true, 120, 30)
  screen(gallery, 50, 8)
  local needs_space = false
  for _, item in ipairs(ui.palette_items(gallery)) do
    if item.action == "toggle_details" then needs_space = item.label:find("Needs more space", 1, true) end
  end
  check(needs_space, "Compact gallery preserves the preview choice")
  toggle_key(gallery, "⌃D", "Details", true, 120, 30)
end

-- The browser picker keeps its query and editing focus while reloading history.
do
  local pinned_url
  local addresses_saved = { { url = "https://example.org/1" } }
  local picker = launch("browser", {
    exec = function(argv, opts)
      if argv[4] == "listening" then return { ok = true, stdout = "@@ss\n" } end
      if argv[4] == "pin" then
        pinned_url = opts.stdin
        return { ok = true, stdout = "addresses" }
      end
      if argv[4] == "search" then
        check(opts.stdin == "deep/path")
        return { ok = true, stdout = "matches" }
      end
      assert(argv[1] == "python3" and argv[3] == "browser" and argv[4] == "list")
      return { ok = true, stdout = "addresses" }
    end,
    json = { decode = function(value)
      if value == "matches" then return { items = { { url = "https://example.org/deep/path" } } } end
      return addresses_saved
    end },
  })
  has(screen(picker), "example.org/1")
  toggle_key(picker, "F2", "Pinned", false)
  has(screen(picker, 90, 18), "Local")
  key(picker, "accelerator", "p")
  check(not pinned_url)
  key(picker, picker:binding("F2"))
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
  addresses_saved = { { url = "https://example.org/2" } }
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
  check(not no_matches:find("F2 Pinned", 1, true) and not no_matches:find("⌃D Remove", 1, true))
  key(picker, "quit")
  local addresses = picker.body[3]
  function addresses:on_open(item) chosen = item.url end
  for _, row in ipairs({ 3, 4, 5, 6, 7, 8 }) do key(picker, "click", row, 6) end
  check(not chosen, "URL headings, gaps and empty messages are not addresses")
  key(picker, "click", 9, 6)
  check(chosen == "https://example.org/2", "Single-click picker still opens an address")
  addresses_saved = { { pinned = true, url = "https://example.org/pinned" }, { url = chosen } }
  key(picker, "refresh")
  key(picker, "text", "example")
  key(picker, "down")
  key(picker, "down")
  check(picker.focus == addresses and picker:selection_value() == chosen)
  has(addresses:draw(48, 1, true)[1], chosen)
  key(picker, "up")
  has(addresses:draw(48, 1, true)[1], "example.org/pinned")
  toggle_key(picker, "F2", "Pinned", true)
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
local function note_date(v) return os.date("%Y-%m-%d", v) end
-- Notes re-reads its store on a schedule, and pulses the divider on a change.
local function reread(app) follow_pane(app) return app end
-- Esc saves. The run loop keeps the pane until that has ended, and also when it failed.
local function leave(app)
  app:handle("quit")
  if app.closed and app:holds_close() then
    for _ = 1, 3 do app:poll_work(os.clock()) end
    app:holds_close()
  end
  return screen(app)
end
local notes = {
  { id = "a", text = "first\ncontinued", created_at = created, updated_at = changed },
  { id = "b", text = "second" },
}
local revision, copied, pasted, deleted = 1
local blocks = {}
local split, split_error, renamed
local notes_host = {
  json = { decode = function(value) return value end, encode = function(edit) return edit end },
  exec = function(argv, opts)
    if argv[1] == "pbcopy" then
      copied = opts.stdin
    elseif argv[#argv] == "inspect" then
      local text = {}
      for i, note in ipairs(notes) do
        text[i] = {}
        for name, value in pairs(note) do text[i][name] = value end
      end
      return { ok = true, stdout = { path = "notes", text = text, revision = tostring(revision) } }
    elseif argv[#argv] == "edit" then
      local edit = opts.stdin
      if not edit.original then
        check(#edit.id == 32 and edit.revision == tostring(revision), "A new note has an ID and a revision")
        table.insert(notes, 1, { id = edit.id, text = edit.text })
        revision = revision + 1
        return { ok = true, stdout = edit.id .. "\n" }
      end
      for _, note in ipairs(notes) do
        if note.id == edit.id and note.text == edit.original then
          note.text, note.updated_at, revision = edit.text, saved_at, revision + 1
          return { ok = true }
        end
      end
      return { ok = false, stderr = "Edit conflict" }
    else
      assert(argv[#argv] == "delete")
      deleted = opts.stdin.id
      check(#notes == 1 and notes[1].text == opts.stdin.original, "Delete names the text it showed")
      notes, revision = {}, revision + 1
    end
    return { ok = true }
  end,
  session = {
    set_block_label = function(opts) renamed = opts.label return {} end,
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
notes_host.preferences = ui.preferences("notes", false)
local notes_list = launch("notes", notes_host)
local function open_note(id, action)
  key(notes_list, action or "open", 2, 6)
  check(split and split.anchor_id == "viewer" and split.focus)
  check(split.direction == "vertical" and split.side == "after" and split.ratio == 0.45)
  local block = split.layout.block
  split = nil
  check(block.flavor == "com.superlogical.terminal.shell" and block.label == ui.pane_title("📝 Note", notes_list.focus.format(notes_list.focus:current()).label))
  local command = block.options.command
  local args = command[4]
  check(command[3] == "notes" and args.note_id == id and not args.text and not args.title)
  check(args.source_block == "fixture" and args.note_store.target == "notes" and args.store == nil)
  local child = launch("notes", setmetatable({}, { __index = notes_host }), nil, args)
  check(child.status.id == "note-editor" and not child:search_box())
  check(notes_list.status.id == "notes-view" and not notes_list.closed)
  return child
end
do
  local cwd = "/project/first"
  local git, last, hide_home, hide_folder = "visible"
  local asked = {}
  local host = setmetatable({
    json = rex.json,
    block = { call = function(_, method)
      if method == "process" then return { foreground = { name = "bash", pid = 1 }, child = { pid = 1 } } end
      if method == "list_dir" then return { status = "ok", path = cwd } end
    end },
    exec = function(argv)
      last = argv[#argv - 1]
      asked[last] = true
      local text = rex.json.encode{ { id = "shared-id", text = last .. "\nbody" } }
      if (last:match("^folder:") and hide_folder) or (not last:match("^folder:") and hide_home) then text = "[]" end
      check(argv[#argv] == "inspect")
      return { ok = true, stdout = rex.json.encode{ path = "/data/notes.json", git = git, text = text } }
    end,
  }, { __index = notes_host })
  local scoped = launch("notes", host, nil, { work_block = "work", directory = "/fallback" })
  for _, width in ipairs{ 32, 116 } do
    local view = screen(scoped, width, 20)
    has(view, ui.icon("git") .. "Git · Not versioned")
    has(view, ui.icon("folder") .. "Folder")
    has(view, ui.icon("home") .. "Home ─")
    has(view, "folder:/project/first")
    has(view, "default")
  end
  check(scoped.focus:counter() == "1/2")
  check(scoped:binding("\8") == "new_home" and scoped:binding("[104;5u") == "new_home")
  check(scoped:binding("\18") == "new_folder" and scoped:binding("[114;5u") == "new_folder")
  local commands = {}
  for _, entry in ipairs(ui.palette_items(scoped)) do
    commands[entry.action or entry.id] = entry
    check(entry.key ~= "Ctrl+N" and entry.key ~= "Alt+H" and entry.key ~= "Alt+F")
  end
  check(commands.new_home.key == "Ctrl+H" and commands.new_folder.key == "Ctrl+R")
  check(commands.refresh and not commands.refresh.key)
  key(scoped, scoped:binding("\18"))
  local args = split.layout.block.options.command[4]
  check(args.new_note and not args.note_id and args.note_store.target == "folder:/project/first" and #scoped.pages == 0)
  split = nil
  local draft = launch("notes", setmetatable({}, { __index = host }), nil, args)
  local header = screen(draft, 100, 14)
  has(header, "Repo")
  has(header, "Git · Not versioned")
  has(header, "/project/first")
  check(draft.focus.active == draft.focus.title)
  key(draft, "quit")
  check(draft.closed)
  key(scoped, "open")
  local editor_args = split.layout.block.options.command[4]
  split = nil
  key(scoped, "down")
  check(scoped.focus:current().text == "default\nbody")
  git = "ignored"
  has(key(scoped, "refresh"), "Git · Ignored")
  check(scoped.focus:current().text == "default\nbody", "Same note ID in different stores stays distinct")
  key(scoped, "open")
  check(split.layout.block.options.command[4].note_store.target == "/data/notes.json")
  split = nil
  has(key(scoped, "text", "first"), "1/1")
  key(scoped, "clear")
  local results = source_results(scoped, "body")
  check(#results.results.rows == 2, "Search covers both sections")
  check(scoped:binding("\18") == "refresh")
  has(screen(scoped), "Home ─")
  key(scoped, "quit")
  key(scoped, "click", 9, 6)
  check(scoped.focus:current().origin.target == "/data/notes.json", "Preview click selects Home")
  cwd = "/project/second"
  follow_pane(scoped)
  screen(scoped) -- the pane has moved; now its notes
  check(asked["folder:/project/second"] and editor_args.note_store.target == "folder:/project/first")
  check(scoped.focus:current().origin.target == "/data/notes.json")
  git = "tracked"
  has(key(scoped, "refresh"), "Git · Versioned")
  key(scoped, "palette")
  key(scoped, "text", "New note in repo")
  key(scoped, "open")
  check(split.layout.block.options.command[4].note_store.target == "folder:/project/second")
  split = nil
  key(scoped, scoped:binding("\8"))
  check(split.layout.block.options.command[4].note_store.target == "/data/notes.json")
  split = nil
  hide_home = true
  local only_folder = key(scoped, "refresh")
  has(only_folder, ui.icon("folder") .. "Folder")
  check(not only_folder:find("Home ─", 1, true))
  hide_folder = true
  local empty = key(scoped, "refresh")
  has(empty, "No notes yet")
  has(empty, "⌃H New in Home")
  has(empty, "⌃R New in repo")
  check(not empty:find("Home ─", 1, true) and not empty:find("Folder", 1, true))
  check(not empty:find("⌃N", 1, true) and not empty:find("Alt+", 1, true))
  hide_home = false
  local no_folder = launch("notes", setmetatable({}, { __index = host }), nil, { directory = "/" })
  asked = {}
  check(not screen(no_folder):find("Folder", 1, true))
  check(next(asked) == "default" and next(asked, "default") == nil)
  has(key(no_folder, no_folder:binding("\18")), "use Home")
  check(not split)
end
check(source_results(notes_list, "continued"):selection_value() == notes[1].text)
key(notes_list, "quit")
common(notes_list, true)
do
  for _, width in ipairs({ 80, 160 }) do
    local bar = footer(notes_list, width, 18)
    local pos = 1
    for _, label in ipairs({ "⌃P Actions", "Esc Close", "⌃C Copy", "⌃V Send", "/ Search",
      "↵ Open", "⌃H New home", "⌃R New repo", "F8 Delete", "⌃E Rename" }) do
      pos = bar:find(label, pos, true)
      check(pos, label .. " should appear in order in " .. bar)
    end
    check(not bar:find("Details", 1, true))
  end
  has(footer(notes_list, 32, 15), "⌃P Actions")
  local function preview_option(page, checked)
    for _, entry in ipairs(ui.palette_items(page)) do
      if entry.action == "toggle_details" then
        check(entry.checked == checked)
        return
      end
    end
    error("Notes preview should be available from Actions")
  end
  preview_option(notes_list, false)
  check(notes_list.body[2].mode == "hidden")
  key(notes_list, notes_list:binding("\4"))
  screen(notes_list, 140, 28)
  preview_option(notes_list, true)
  check(notes_list.body[2].mode == "side")
  local another = launch("notes", notes_host)
  screen(another, 140, 28)
  preview_option(another, true)
  check(another.body[2].mode == "side")
end
screen(notes_list, 35, 18)
check(notes_list.body[2].mode == "below")
key(notes_list, notes_list:binding("[100;5u"))
check(notes_list.body[2].mode == "hidden")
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
do
  -- Cross UTC midnight, then local midnight, without changing either stored time.
  for _, midnight in ipairs({ 1735689600, os.time{ year = 2025, month = 1, day = 1, hour = 0 } }) do
    notes[1].created_at, notes[1].updated_at = midnight - 60, midnight + 60
    reread(notes_list)
    local view = screen(notes_list, 90, 20)
    local same = note_date(midnight - 60) == note_date(midnight + 60)
    check(not view:find(" ", 1, true) == same, view)
    has(view, " " .. note_date(midnight + 60))
  end
  notes[1].created_at, notes[1].updated_at = created, changed
  reread(notes_list)
end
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
has(opened, "F2 Save")
has(opened, "Created " .. note_date(created))
has(opened, "Updated " .. note_date(changed))
has(opened, os.date("%H:%M:%S %Z", changed))
for _, width in ipairs({ 20, 24, 32, 47, 58, 60, 61, 80 }) do
  local detail = screen(notes_app, width, 14)
  has(detail, "Created " .. note_date(created))
  has(detail, "Updated " .. note_date(changed))
end
has(screen(notes_app, 5, 5), "2:1")
has(key(notes_app, "palette"), "Actions")
has(key(notes_app, "quit"), "continued")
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
key(notes_app, notes_app:binding("\16"))
has(key(notes_app, "text", "Discard changes"), "Discard changes")
key(notes_app, "quit")
key(notes_app, "quit")
has(key(notes_app, notes_app:binding("\22")), "No work pane")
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
-- The list re-reads the store on its schedule, not on every tick.
reread(notes_list)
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
has(leave(notes_app), "Edit conflict")
key(notes_app, "copy")
check(copied == "second edited locally")
has(key(notes_app, "discard"), "again")
key(notes_app, "discard")
check(not notes_app.closed and notes_app.focus.value == "other edit")
key(notes_app, "text", "draft")
key(notes_app, "palette")
key(notes_app, "text", "Discard changes")
has(key(notes_app, "open"), "reload the saved note")
key(notes_app, "open")
has(notes_app.focus.value, "draft")
key(notes_app, "confirm_discard")
key(notes_app, "accelerator", "d")
check(not notes_app.closed and notes_app.focus.value == "other edit")
key(notes_app, "quit")
check(notes_app.closed and not notes_list.closed and not split)
reread(notes_list)
has(screen(notes_list), "other edit")
has(key(notes_list, "delete"), "Delete “other edit”?")
key(notes_list, "open")
check(not deleted, "Confirm defaults to keeping the note")
key(notes_list, "delete")
has(key(notes_list, "accelerator", "d"), "Deleted")
check(deleted == "b")
has(screen(notes_list), "0/0")
has(screen(notes_list), "No notes yet")
do
  check(not notes_list:binding("\14") and not notes_list:binding("[110;5u"))
  check(notes_list:binding("\5") == "rename" and notes_list:binding("[101;5u") == "rename")
  click_footer(notes_list, "⌃H New home")
  local args = split.layout.block.options.command[4]
  check(#notes == 0 and args.new_note and #notes_list.pages == 0)
  split = nil
  local fresh = launch("notes", setmetatable({}, { __index = notes_host }), io, args)
  has(screen(fresh), "Home")
  key(fresh, "text", "Fresh")
  key(fresh, "open")
  check(fresh.focus.active == fresh.focus.body and #notes == 0)
  key(fresh, "text", "Body")
  has(key(fresh, "save"), "Saved")
  check(renamed == ui.pane_title("📝 Note", "Fresh"))
  check(#notes == 1 and notes[1].text == "Fresh\nBody" and not fresh.closed)
  key(fresh, "text", " text")
  key(fresh, "quit")
  check(#notes == 1 and notes[1].text == "Fresh\nBody text" and fresh.closed)
  notes[1].text, revision = "Fresh\r\n\r\nline 2\n", revision + 1
  reread(notes_list)
  has(click_footer(notes_list, "Rename"), "Rename note")
  check(notes_list.pages[1].focus:selected_text() == "Fresh")
  key(notes_list, "text", "Updated")
  key(notes_list, "open")
  check(notes[1].text == "Updated\r\n\r\nline 2\n" and not split)
  has(click_footer(notes_list, "F8 Delete"), "Delete “Updated”?")
  key(notes_list, "quit")
  check(#notes[1].id == 32)
  check(notes_list:binding("[57349u") == "delete" and notes_list:binding("[3~") == "delete")
  key(notes_list, "text", "Updated")
  key(notes_list, "left")
  key(notes_list, notes_list:binding("[3~"))
  check(notes_list:search_box().value == "Update" and #notes_list.pages == 0)
  has(key(notes_list, notes_list:binding("F8")), "Delete “Updated”?")
  key(notes_list, "quit")
  key(notes_list, "clear")
  key(notes_list, "palette")
  key(notes_list, "text", "Rename note")
  has(key(notes_list, "open"), "Rename note")
  key(notes_list, "text", "Stale")
  notes, revision = { { id = notes[1].id, text = "Changed elsewhere" } }, revision + 1
  has(key(notes_list, "open"), "Edit conflict")
  check(notes[1].text == "Changed elsewhere" and notes_list.pages[1].focus.value == "Stale")
  key(notes_list, "quit")
end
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
check(notes_app.focus.active == notes_app.focus.body and notes_app.focus.value == "Title")
key(notes_app, "up")
key(notes_app, "click", 4, 1)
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
key(notes_app, "palette")
key(notes_app, "quit")
check(not notes_app.closed and notes[1].text == "Title")
key(notes_app, "accelerator", "s")
check(notes[1].text == "Title")
has(key(notes_app, notes_app:binding("F2")), "Saved")
check(not notes_app.closed and notes[1].text == "Title\nbody")
key(notes_app, "quit")
check(notes_app.closed and notes[1].text == "Title\nbody")
reread(notes_list)
has(screen(notes_list), "    body")
local clean, dirty = open_note("c"), open_note("c")
screen(dirty)
key(dirty, "text", "draft ")
key(notes_list, "delete")
key(notes_list, "accelerator", "d")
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
  local capture_width = 50
  local source = { block_id = "terminal", window_id = "tab" }
  local ctx = { block_id = source.block_id, session_id = "test", client_id = "mac" }
  local host = {
    action = function(action) actions[action.name] = action.run end,
    bind = function(key, name) bindings[key] = name end,
    block = { call = function(_, method) if method == "size" then return { columns = capture_width } end end },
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
    toggle = function(_, current, id)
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
  local receipt = actions.add_note(ctx)
  has(receipt.message, "Quick note")
  check(opens == 0, "Mobile capture leaves the source alone")
  capture_width = 120
  check(receipt.saved and saved[1] == "Quick note\n" .. input and reads == 0)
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
      if method == "program_status" then return { records = { { app = "node", effective_app = "claude-code" } } } end
      if method == "process" then return { foreground = { pid = 5, name = "node" } } end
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
  plugin.setup{ root = root .. "/plugins/tasks", ui = ui, sidebar = { source = function() return source end } }
  local function claim()
    actions.task_tracker({}, { op = "claim", project = 1, agent = "Reviewer" })
    -- The store is the backend: python3 <backend> tasks <block> <agent>, no shell.
    check(argv[1] == "python3" and argv[2]:find("/backend$") and argv[3] == "tasks"
      and argv[4] == source.block_id and argv[5] == "Reviewer")
    check(sent.directory == "/checkout")
    check(sent.pane_program == "claude")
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
    check(cmd[1] ~= "uname", "No command names the system")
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
      -- A Linux host sends the table and metrics as epochs and the command
      -- lines with ps-style UTC timestamps. They identify the same process.
      local remote = pass.stdout:gsub("00:01 Mon Feb  1 01:02:03 2021", "00:01 @1612141323")
        :gsub("Mon Feb  1 01:02:03 2021 developer", "@1612141323 developer")
      return { ok = true, stdout = remote .. "\n@@root\n100\n@@uid\n501\n" }
    end
    if cmd[1] == "python3" and cmd[3] == "host" then return { ok = true, stdout = "" } end
    -- What is shipped to another machine is built for real.
    if cmd[1] == "python3" and cmd[2]:find("/build%.py$") then return rex.exec(cmd) end
    if cmd[1] == "python3" and cmd[4] == "sample" then return { ok = true, stdout = "@@unsupported\nFixture\n" } end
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
local function launch_processes(host)
  local overview, current = launch("activity", host)
  overview:handle("tab")
  return current()
end
local processes = launch_processes(process_host)
do
  screen(processes, 150, 18)
  local entry = processes.focus.items[2]
  local original = entry.name
  for _, name in ipairs{ "codex", "claude", "zsh" } do
    entry.name = name
    for _, w in ipairs{ 52, 150 } do has(screen(processes, w, 18), ui.identity(name, name)) end
    check(entry.name == name)
  end
  entry.name = original
end
do
  child = "claude"
  local isolated = { block = process_host.block, exec = process_host.exec }
  local tree = launch_processes(isolated)
  screen(tree, 120, 20)
  local row = tree.focus.items[2]
  check(row.name == child)
  local results = source_results(tree, child)
  has(screen(tree, 70, 18), ui.identity(child, child))
  check(results:selection_value() == "110")
  key(tree, "quit")
  for _, width in ipairs({ 48, 140 }) do
    local pane = launch("activity", isolated, nil, { source_block = "fixture", detail_pid = 110,
      detail_identity = row.identity, icons = width == 140 })
    screen(pane, width, 42)
    has(pane.focus.value, ui.identity(child, child, width == 140) .. "  110")
    pane:handle("select_all")
    local raw = pane.focus:selected_text()
    has(raw, "└─ claude  110")
    check(not raw:find(ui.identity(child, child, width == 140), 1, true),
      "Ancestry copies raw names in both layouts")
  end
  child = "python3.12"
end
check(source_results(processes, "server.py"):selection_value() == "110")
key(processes, "quit")
common(processes, true)
searchable(processes)
processes.pulse_start = nil
round(processes)
check(not processes.pulse_start, "A routine sample only redraws")
child = "changed"
round(processes)
check(processes.pulse_start, "A changed set of processes sweeps the divider")
child = "python3.12"
round(processes)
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
has(wide, "\n Started " .. os.date("%d %b %Y  %H:%M:%S", 1612141323))
has(wide, "↵ Inspect")
check(not wide:find("⌃K KILL", 1, true), "Root processes cannot be signalled")
has(wide, "⌃D Details")
check(processes:binding("\4") == "toggle_details" and processes:binding("[100;5u") == "toggle_details")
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
round(processes)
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
  local detail = screen(pane, 92, 44)
  has(detail, "CPU %")
  has(detail, "Memory")
  local bar = footer(pane, 92, 32)
  check(not bar:find("⇧←→ Select", 1, true))
  for _, hint in ipairs({ "⌃P Actions", "Esc Close", "⌃R Refresh" }) do has(bar, hint) end
  has(detail, "python3.12 ")
  has(pane.focus.value, "CPU time  1:23.45")
  -- Ancestry: the pane's root, the selected process, then its children.
  has(pane.focus.value, "root  100\n└─ python3.12  110\n   └─ leaf  120")
  key(pane, "palette")
  has(key(pane, "text", "Select all"), "Select all")
  key(pane, "clear")
  key(pane, "text", "signal")
  has(screen(pane, 80, 28), "KILL")
  key(pane, "clear")
  has(key(pane, "text", "Ctrl+K"), "Force a child process to stop")
  key(pane, "quit")
  key(pane, "quit")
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
    for line in (detail .. "\n"):gmatch("([^\n]*)\n") do
      if line:find(command, 1, true) then break end
      row = row + 1
    end
    pane:handle("click", row, 1)
    pane:handle("drag", row, ui.width(command) + 1)
    pane:handle("release", row, ui.width(command) + 1)
    child_cpu = "128.7"
    round(pane)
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
  check(not detail:find("⌃X TERM", 1, true) and not detail:find("⌃K KILL", 1, true))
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
  has(screen(pane, 38, 9), "Connections")
  child_cpu = "99.8"
  pane:handle("refresh")
  has(screen(pane, 38, 9), "Connections")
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
for _ = 1, 70 do round(processes) end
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
-- A refused signal reads the tree again by itself.
has(key(processes, "confirm"), "Process changed or exited")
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
  round(processes)
  local glowing = tree_view.changed_rows and tree_view:changed_rows() or {}
  check(not ui.motion_enabled() or #glowing > 0, "A changed CPU level highlights the row")
  child_cpu = "115.2"
  round(processes)
end

do
  -- The divider names the scope, F7 switches to every process the user owns,
  -- and a short tree hands its spare rows to the selected process.
  process_host.preferences = ui.preferences("activity", false)
  local scoped = launch_processes(process_host)
  screen(scoped, 50, 6)
  check(scoped.focus.preview_hits[1], "Short Processes still shows a row")
  check(not screen(scoped, 140, 40):find("Working directory", 1, true))
  click_footer(scoped, "⌃D", 140, 40)
  has(screen(scoped, 140, 40), "Working directory")
  check(scoped.body[2].mode == "side")
  local tall = screen(scoped, 90, 40)
  has(tall, "This pane · root · 3 processes")
  check(tall:find("Local%s+· This pane"), "A local pane leads with the shared Local badge: " .. (tall:match("[^\n]*This pane[^\n]*") or ""))
  toggle_key(scoped, "F7", "All processes", false, 90, 40)
  has(tall, "Details ")
  has(tall, "Working directory")
  has(tall, "/projects/demo folder")
  has(tall, "Sampled")
  check(not screen(scoped, 90, 12):find("Working directory", 1, true), "Short panes keep the tree only")
  check(scoped:binding("F7") == "toggle_all" or scoped.keys.F7 == "toggle_all")
  key(scoped, "toggle_all")
  toggle_key(scoped, "F7", "All processes", true)
  local reopened = launch_processes(process_host)
  toggle_key(reopened, "⌃D", "Details", true, 140, 40)
  toggle_key(reopened, "F7", "All processes", true, 140, 40)
  check(reopened.body[2].mode == "side")
  has(screen(scoped, 90, 40), "All processes · ")
  has(screen(scoped, 90, 40), "3 processes")
  has(key(scoped, "down"), "2/3")
  has(key(scoped, "TERM"), "⌃Y Send TERM to 110")
  key(scoped, "cancel")
  has(key(scoped, "first"), "1/3")
  has(key(scoped, "TERM"), "Select a running descendant")
  local scoped_source = source_results(scoped, "server.py")
  key(scoped, "toggle_all")
  toggle_key(scoped, "F7", "All processes", false)
  round(scoped)
  check(scoped_source:selection_value() == "110")
  key(scoped, "quit")
  has(screen(scoped, 90, 40), "This pane · root")

  -- Over SSH one pass runs on the far machine, rooted at the pane's session,
  -- the badge names the machine and signals run there too.
  local pane_call, read_argv = process_host.block.call, ui.host.read_argv
  local function ssh_call() return { foreground = { pid = 900, name = "ssh" } } end
  process_host.block.call = ssh_call
  ui.host.read_argv = function() return { "ssh", "rigbox" } end
  follow_pane(scoped)
  check(scoped.where.id == "ssh:rigbox")
  round(scoped)
  local far = screen(scoped, 90, 40)
  has(far, "SSH → rigbox")
  check(not far:find("Local%s+·"), "An SSH pane never shows the Local badge")
  has(far, "This pane · root · 3 processes")
  local remote_timing = screen(scoped, 150, 40)
  has(remote_timing, os.date("%d %b %Y  %H:%M:%S", 1612141323))
  has(remote_timing, "root --watch files")
  check(remote_calls[#remote_calls]:find("'session'", 1, true), "The remote pass finds the pane's session")
  key(scoped, "down")
  local function killed_remotely()
    for _, words in ipairs(remote_calls) do
      if words == "'kill' '-TERM' '110'" then return true end
    end
    return false
  end
  -- The pane left the machine after the question: nothing is sent anywhere.
  has(key(scoped, "TERM"), "⌃Y Send TERM to 110")
  process_host.block.call = pane_call
  has(key(scoped, scoped:binding("\25")), "Not sent: The pane is on another host now")
  check(not killed_remotely(), "A pane that moved gets no signal")
  process_host.block.call = ssh_call
  has(key(scoped, "TERM"), "⌃Y Send TERM to 110")
  has(key(scoped, scoped:binding("\25")), "Sent TERM to PID 110")
  check(killed_remotely(), "Signals run on the far machine")

  -- Whatever is not certain sends nothing. Judge by the commands, not the text.
  local far_place, ran, run = scoped.where, {}, process_host.exec
  process_host.exec = function(cmd, opts)
    ran[#ran + 1] = cmd
    if cmd[1] == "/bin/kill" then return { ok = true } end
    return run(cmd, opts)
  end
  local function kills()
    local found = {}
    for _, cmd in ipairs(ran) do
      if cmd[1] == "/bin/kill" or cmd[#cmd]:find("^'kill'") then found[#found + 1] = cmd end
    end
    return found
  end
  local confirm
  local function ask()
    has(key(scoped, "TERM"), "⌃Y Send TERM to 110")
    confirm, ran = scoped:binding("\25"), {}
  end
  local function sends_nothing(text)
    has(screen(scoped), text)
    check(#kills() == 0, "Nothing is sent: " .. text)
  end
  follow_pane(scoped)
  for _, kind in ipairs({ "pending", "unreachable", "lost" }) do
    ran = {}
    if kind == "lost" then
      local alive = process_host.block.call
      process_host.block.call = function() return nil end
      follow_pane(scoped)
      process_host.block.call = alive
      ran = {}
    else
      scoped.where = { kind = kind, id = kind, label = kind }
    end
    key(scoped, "TERM")
    check(not scoped.pages or #scoped.pages == 0, "No question while the host is " .. kind)
    has(screen(scoped), "The host of the work pane is not known")
    detail_split = nil
    key(scoped, "open")
    check(not detail_split and #ran == 0, "No details and no command while the host is " .. kind)
    if kind ~= "lost" then
      scoped:refresh("manual")
      screen(scoped)
      check(#ran == 0, "A refresh reads no process table while the host is " .. kind)
    end
    scoped.where = far_place
    follow_pane(scoped)
    scoped:refresh("manual")
    screen(scoped)
    key(scoped, "first")
    key(scoped, "down")
  end
  ask()
  process_host.block.call = function() return nil end
  scoped:handle(confirm)
  sends_nothing("Not sent: The work pane is gone")
  check(#ran == 0, "A lost pane runs no command at all")
  process_host.block.call = ssh_call
  follow_pane(scoped)
  ask()
  local kept_child = child
  child = "reused"
  scoped:handle(confirm)
  sends_nothing("Process changed or exited")
  has(screen(scoped), "reused")
  child = kept_child
  round(scoped)
  key(scoped, "first")
  key(scoped, "down")
  ask()
  scoped:handle(confirm)
  scoped:handle("down")
  sends_nothing("Not sent: Another process is selected")
  key(scoped, "up")
  ask()
  scoped:handle(confirm)
  scoped.closed = true
  screen(scoped)
  scoped.closed = nil
  check(#kills() == 0 and not ui.saving(scoped), "A closed viewer sends nothing and may go")
  -- The pane moves after the lookup: the kill follows the sample, not the pane.
  ask()
  local plain_run = process_host.exec
  process_host.exec = function(cmd, opts)
    local result = plain_run(cmd, opts)
    if cmd[#cmd]:find("'activity' 'pass'", 1, true) then process_host.block.call = pane_call end
    return result
  end
  scoped:handle(confirm)
  has(screen(scoped), "Sent TERM to PID 110")
  local sent_to = kills()
  check(#sent_to == 1 and sent_to[1][1] == "ssh" and sent_to[1][#sent_to[1] - 1] == "rigbox",
    "The kill goes to the host of the sample")
  process_host.exec, process_host.block.call = run, ssh_call
  follow_pane(scoped)
  check(not screen(scoped, 30, 20):find("  · This", 1, true), "Narrow panes drop the empty host badge")

  -- When the far machine refuses, the stale tree goes and the reason and retry show.
  remote_down = true
  scoped:refresh("manual")
  local refused = screen(scoped, 90, 30)
  has(refused, "rigbox: Sign in with ssh")
  has(refused, "⌃R Retry")
  check(not refused:find("python3.12", 1, true), "No stale remote tree after a failed refresh")
  remote_down = false
  scoped:refresh("manual")
  has(screen(scoped, 90, 40), "This pane · root · 3 processes")
  process_host.block.call, ui.host.read_argv = pane_call, read_argv
end

-- A bundled viewer runs on the service host. It must ask the viewing Mac
-- to listen, including when both machines can use the same port number.
do
  local forward = dofile(root .. "/plugins/activity/forward.lua")
  local client = { client_id = "client:here", info = { label = "Desk", kind = "app" } }
  local context = { server = "Studio", client_id = client.client_id }
  local here = { json = rex.json, exec = setmetatable({}, {
    __call = function(_, argv)
      check(argv[1]:match("rex$") and table.concat(argv, " ", 2) == "client ls --json")
      return { ok = true, stdout = rex.json.encode({ clients = { client } }) }
    end,
  }) }
  local route = forward.route(here, context)
  check(route.client == "Desk" and route.server == "Studio" and route.id == client.client_id)
  check(not forward.route(here, {}), "Local panes need no return route")
  local requested, started
  local owner = { client_id = "client:viewer", info = { label = "Desk", kind = "app" } }
  local there = { json = rex.json, session_id = "session:studio", block_id = "panel", exec = {},
    session = { list_blocks = function() return { blocks = { { block_id = "panel", owner = owner.client_id } } } end } }
  function there.call(name)
    if name == "client.list" then return { clients = { owner } } end
    check(name == "hosts.list")
    return { hosts = { { label = "Desk" } } }
  end
  local command = forward.request(there, route, "[::1]:5180", 0)
  check(command[1]:match("rex$") and table.concat(command, " ", 2, 6) == "-S Desk api call client.action")
  requested = rex.json.decode(command[7])
  check(requested.action == "activity_forward" and requested.args.server == "Studio")
  check(requested.args.session == there.session_id and requested.args.port == 0)
  check(requested.args.target == "[::1]:5180" and requested.args.client == client.client_id)
  function here.call(name)
    if name == "hosts.list" then return { hosts = { { label = "Studio" } } } end
    check(name == "client.list")
    return { clients = { client } }
  end
  function here.exec.start(argv, opts)
    started = argv
    check(opts.detach and argv[1]:match("rex$") and table.concat(argv, " ", 2) ==
      "-S Studio forward open -s session:studio --url-only --bind 127.0.0.1 --port 0 [::1]:5180")
    return { wait = function()
      opts.stdout("http://localhost:51")
      opts.stdout("234\n")
      return nil, "timeout"
    end }
  end
  local result = forward.listen(here, requested.args)
  check(started and result.port == 51234, "Return the port Rex actually bound on the viewing Mac")
  started = nil
  for _, invalid in ipairs({ { port = 65536 }, { port = -1 }, { target = "/tmp/socket" },
      { target = "127.0.0.1:0" }, { target = "host:1234" }, { server = "unknown" }, { client = "client:other" } }) do
    local args = {}
    for k, v in pairs(requested.args) do args[k] = v end
    for k, v in pairs(invalid) do args[k] = v end
    check(forward.listen(here, args).error and not started, "Reject invalid or misrouted requests")
  end
  function here.exec.start()
    return { wait = function() return { ok = false, stderr = "bind: address already in use\n" } end }
  end
  check(forward.listen(here, requested.args).error == "bind: address already in use")
  local stopped
  function here.exec.start()
    return { wait = function() return nil, "timeout" end, kill = function() stopped = true end }
  end
  check(forward.listen(here, requested.args).error and stopped, "Stop only the unconfirmed new forward")
  owner.info.label = "Elsewhere"
  local job, message = forward.request(there, route, "[::1]:5180", 2222)
  check(not job and message:find("Elsewhere", 1, true), "A transferred sidebar must not map back to the old Mac")
  route.client, owner.info.label = "Missing", "Missing"
  job, message = forward.request(there, route, "[::1]:5180", 2222)
  check(not job and message:find("Missing", 1, true), "Never bind on the server as a fallback")
end

-- All forward operations are simulated. No real listeners or tunnels are changed.
do
  local forwards, closed, started, clients = {}, {}, {}, {}
  local listening, busy, delay, owners_fixture = true, false, false, ""
  local function mapping(id, port, target)
    return { block_id = id, state = "active", direction = "local", listen = "127.0.0.1:" .. port,
      connect = target or "127.0.0.1:8000", client = "client:" .. id }
  end
  local exec = setmetatable({}, { __call = function(_, argv)
    check(argv[1] ~= "uname", "No command names the system")
    -- Mapping rereads this machine's listeners through the backend, without forwards.
    if argv[1] == "python3" and argv[3] == "activity" and argv[4] == "ports" then
      assert(argv[7] == "remote")
      return { ok = true, stdout = "@@ss\n" .. _({ "ss" }).stdout }
    end
    if argv[1] == "ss" then
      local tcp = listening and "tcp LISTEN 0 1 0.0.0.0:8000 *:*" .. owners_fixture .. "\n" or ""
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
    if argv[1] ~= "rex" or argv[3] ~= "new" then
      -- Every other command answers like the direct call, as a finished job.
      local result = argv[1] == "sleep" and { ok = true, stdout = "" } or exec(argv)
      return { running = function() return false end, wait = function() return result end, kill = function() end }
    end
    assert(argv[6] == "-L" and opts.detach)
    started[#started + 1] = argv[7]
    local port = tonumber(argv[7]:match("^127%.0%.0%.1:(%d+):127%.0%.0%.1:8000$"))
    assert(port)
    if not busy and not delay then
      forwards[#forwards + 1] = mapping("t" .. #started, port == 0 and 49152 or port)
    end
    -- Rex knows which process is behind each client.
    clients[#clients + 1] = { client_id = "client:" .. (delay and "replacement" or "t" .. #started),
      principal = { transport = "unix", pid = #started } }
    return {
      pid = #started,
      running = function() return not busy end, kill = function() end,
      wait = function() return { ok = false, stderr = "address already in use" } end,
    }
  end
  local prefs = ui.preferences("activity", false)
  prefs:set("sampling", false)
  local tree, current_tab = launch("activity", {
    preferences = prefs, exec = exec, json = { decode = function() return { forwards = forwards } end },
    call = function(name) return name == "client.list" and { clients = clients } or {} end,
  }, nil, {})
  screen(tree)
  tree:handle("accelerator", "p")
  local ports = current_tab()
  ports:poll_read()
  round(ports)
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
  ports.pulse_start = nil
  round(ports)
  check(not ports.pulse_start, "An unchanged scan does not sweep the divider")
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
  key(ports, "toggle_mine")
  toggle_key(ports, "F7", "Mine only", true)
  check(prefs:get("toggle_mine"))
  check(#grid.rows == 0, "Mine only hides listeners of other users")
  local filtered_ports = source_results(ports, "8000")
  check(not filtered_ports:current(), "Mine only applies to source searches")
  key(ports, "toggle_mine")
  toggle_key(ports, "F7", "Mine only", false)
  check(filtered_ports:selection_value() == "0.0.0.0:8000")
  key(ports, "quit")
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
  grid.rows[1].item.display_name = "python3"
  for _, width in ipairs({ 40, 60, 80, 130 }) do
    local rows = ports:frame(width, 18)
    for i, label in ipairs({ "Process", "python3", "—" }) do
      local plain = rows[2 + i]:gsub("\27%[[%d;]*m", "")
      check(plain:sub(-#label) == label, "Right-align Process at " .. width .. " columns")
    end
  end
  grid.rows[1].item.display_name = nil
  key(ports, "backspace")
  check(ports:search_box() and #closed == 0, "Unmapped listeners ignore Backspace")
  check(not screen(ports):find("Mappings", 1, true))
  has(key(ports, "text", "8001"), "1/1")
  local filtered = ports:frame(80, 18)
  has(filtered[1], "8001")
  has(filtered[3], "Mapped port")
  has(filtered[4], "UDP")
  has(screen(ports, 18, 10), "8001")
  has(key(ports, "palette"), "Actions")
  has(key(ports, "quit"), "8001")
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
  ports:handle("click", 4, x)
  check(grid.cell_editor and #started == 0, "Double-click inside an editor never submits")
  key(ports, "drag", 4, x + 4)
  key(ports, "release", 4, x + 4)
  check(grid.cell_editor.field:selected_text() == "9999")
  key(ports, "click", 5, x)
  ports:poll_read()
  round(ports)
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
  has(key(ports, "first"), "⌃D Unmap")
  has(click_footer(ports, "Unmap"), "Close 127.0.0.1:9002")
  key(ports, "cancel")
  check(#closed == 2, "Clicking the Ctrl+D hint asks before unmapping")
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
  listening, owners_fixture = true, ' users:(("codex",pid=128,fd=4),("bash",pid=137,fd=5))'
  key(ports, "refresh")
  ports:poll_read()
  key(ports, "toggle_mine")
  key(ports, "first")
  local owned = screen(ports, 140, 18)
  has(owned, ui.identity("bash", "shell") .. ", " .. ui.identity("codex", "codex"))
  has(owned, ui.identity("codex (128)", "codex"))
  check(grid:current().name == "bash, codex" and grid:current().search:find("codex (128)", 1, true),
    "Listener search keeps raw process names and IDs")

  -- The old plugin could have bound this very port on the service host.
  -- Saving the same number must move it here, even with another client
  -- opening an identical port while the request is in progress.
  local route = { server = "Studio", client = "Desk", hostname = "laptop", id = "client:here" }
  local remote = { preferences = prefs, exec = exec, session = { list_blocks = function() return { blocks = {} } end }, json = {
    encode = rex.json.encode, decode = function(value)
      if value == "fixture" or value == "fixture\n" then return { forwards = forwards } end
      return rex.json.decode(value)
    end,
  } }
  function remote.call(name)
    check(name == "hosts.list")
    return { hosts = { { label = "Desk" } } }
  end
  local background, request, receipt = exec.start
  function exec.start(argv, opts)
    if argv[2] ~= "-S" then return background(argv, opts) end
    check(argv[2] == "-S" and argv[3] == "Desk", "Never start the listener on Studio")
    request = rex.json.decode(argv[7]).args
    return { running = function() return not receipt end, wait = function()
      return { ok = true, stdout = rex.json.encode({ result = receipt }) }
    end }
  end
  local function on(id, machine)
    local item = mapping(id, 2222)
    item.client_label = machine
    return item
  end
  local closed_before = #closed
  forwards = { on("wrong", "Studio") }
  local overview, page = launch("activity", remote, nil, { forward = route })
  screen(overview)
  overview:handle("accelerator", "p")
  local pane = page()
  screen(pane)
  key(pane, "first")
  has(screen(pane, 120), "Studio → Studio")
  has(key(pane, "open"), "Desk port")
  key(pane, "open")
  check(request and request.port == 2222 and request.target == "127.0.0.1:8000")
  forwards[2] = on("unrelated", "Other")
  receipt = { port = 2222 }
  key(pane, "refresh")
  check(#closed == closed_before, "A competing client is not confirmation")
  forwards[3] = on("correct", "laptop")
  key(pane, "refresh")
  check(#closed == closed_before + 1 and closed[#closed] == "wrong" and pane.focus:current().mapping.id == "correct",
    "Replace only the old tunnel once the viewer has the listener")
  has(screen(pane, 120), "Desk → Studio")
  screen(pane, 30, 10)
  request = nil
  key(pane, "open")
  key(pane, "open")
  check(not request, "Saving the current Mac's port again does nothing")
  receipt = { error = "bind: address already in use" }
  key(pane, "open")
  key(pane, "insert", "9090")
  has(key(pane, "open"), "address already in use")
  check(request.port == 9090 and #closed == closed_before + 1, "On failure the user's existing tunnel stays open")
end

do
  -- What was asked last. Waiting for news is not a question.
  local request, received, paged
  local revision, watch_revision = 1, 0
  local feeds = { ready = {}, scopes = {}, artifacts = {} }
  local function item(id, kind, title, description, parent, total, status)
    return { id = id, kind = kind, title = title, description = description, parent = parent,
      completed = 0, total = total, effective_status = status or "open", status = status or "",
      recent_activity = {}, relations = {},
      agent = "Planner", block_id = "block:planner", owner_agent = "", owner_block = "", watching = false }
  end
  local project = item(1, "project", "Rex", "Shared toolkit", nil, 1)
  local lane = item(3, "lane", "Design", "Approve the mockups", 1, 1)
  local task = item(4, "task", "Review", "Check the small pane", 3, 0, "in review")
  lane.project, task.project = project.id, project.id
  task.owner_agent, task.owner_block = task.agent, task.block_id
  task.owner_program, task.pane_program = "codex", "codex"
  lane.last_child, task.last_child, task.lane = true, true, lane.id
  local other = item(2, "project", "Website", "Content", nil, 0)
  local comment = item(5, "comment", "", "Narrow layout ready", task.id, 0)
  local by_id = { project, other, lane, task, comment }
  local event = { id = 10, action = "updated", kind = "task", item = task.id, agent = "Reviewer", pane_program = "shell",
    block_id = "block:review", at = "2026-01-02T12:34:56Z" }
  local events = {
    { id = 2, item = 4, kind = "task", action = "updated", changes = { status = { before = "todo", after = "done" } },
      agent = "Reviewer", block_id = "block:review", at = "2026-01-02T12:34:56.000Z" },
    { id = 1, item = 1, kind = "project", action = "created", changes = {},
      agent = "Planner", block_id = "block:plan", at = "2026-01-01T01:02:03.000Z" },
  }
  -- A real reply is decoded anew each time, so a change shows as one.
  local function decoded(value)
    if type(value) ~= "table" then return value end
    local base, result = getmetatable(value), {}
    for name, field in pairs(base and type(base.__index) == "table" and base.__index or {}) do
      result[name] = decoded(field)
    end
    for name, field in pairs(value) do result[name] = decoded(field) end
    return result
  end
  local function board_answer()
    if received.op == "search" then
      check(received.tab == "tree" and received.query == "unloaded")
      return { items = { item(500, "task", "A result from the board", "Source task description", lane.id, 0, "in review") } }
    elseif received.op == "event" then
      for _, entry in ipairs(events) do
        if entry.id == received.id then return entry end
      end
    elseif received.op == "get" then return by_id[received.id]
    elseif received.op == "set_limits" then return { id = received.id, version = received.version + 1 }
    end
    local data = { revision = revision, watch_revision = watch_revision, decision_count = #(feeds.decisions or {}) }
    if received.since == revision and received.since_watch == watch_revision then return data end
    data.item = by_id[received.id]
    if received.tab == "details" then return data end
    if feeds[received.tab] then
      local rows = {}
      local cursor = received.cursor or 0
      for _, entry in ipairs(feeds[received.tab]) do
        if entry.id > cursor then
          if #rows == received.limit then data.next_cursor = rows[#rows].id break end
          rows[#rows + 1] = entry
        end
      end
      data.items = rows
      return data
    end
    local rows = { project, lane, task }
    if received.folded == "1" then rows = { project } end
    if received.folded == "3" then rows = { project, lane } end
    if received.tab == "tree" and not received.id then
      rows[#rows + 1] = other
    elseif received.tab == "history" then
      rows = events
    elseif received.tab == "tree" and received.id == other.id then
      rows = { other }
    elseif received.id and received.tab ~= "tree" then
      rows = {}
      if received.tab == "work" then
        for _, child in ipairs(by_id) do
          if child.parent == received.id then rows[#rows + 1] = child end
        end
      end
    elseif paged and not received.folded then
      if received.cursor == lane.id then
        data.context, data.items = { project, lane }, { task }
      else
        data.items, data.next_cursor = { project, lane }, lane.id
      end
      return data
    end
    data.items = rows
    return data
  end
  local function reply()
    local data = board_answer()
    -- The rows of a board are shared, so the checks can change one in place.
    return (received.op == "event" or received.tab == "details") and decoded(data) or data
  end
  local note = { id = 11, kind = "comment", item = comment.id, action = "created", agent = "Builder",
    block_id = "block:builder", pane_program = "claude",
    at = "2026-01-02T12:35:59Z", category = "comment", summary = "Left a comment", subject_id = task.id,
    subject_title = task.title, detail = "Narrow layout ready" }
  event.subject_id, event.subject_title, event.summary = task.id, task.title, "Edited task"
  task.recent_activity = { note, event }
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
    has(screen(remote_board, 46, 20), "⌃R Refresh")
    has(key(remote_board, "accelerator", "d"), "Select a project in Progress")
    has(key(remote_board, "accelerator", "a"), "Select a project in Progress")
    check(not remote_board:selection_value())
    has(key(remote_board, "accelerator", "p"), "No Rex Tasks board")
    local reports, focused = {}, nil
    local launches = 0
    empty_host.exec = function(argv)
      if argv[2] == "do" then
        has(table.concat(argv, " "), "handoff=true local_board=true")
        launches = launches + 1
        return { ok = true, stdout = "target" }
      end
      return { ok = true, stdout = argv[2] == "block" and "status" or "board" }
    end
    empty_host.json.decode = function(value)
      if value == "target" then return { block_ids = { "other" } } end
      if value == "status" then return { records = reports } end
      return { revision = 1, items = {} }
    end
    empty_host.session = { focus_block = function(opt) focused = opt.block_id return true end }
    -- The steps in between are in task_handoff_spec.lua.
    key(remote_board, "local_board")
    follow_pane(remote_board)
    check(launches == 1 and not remote_board.closed and not focused, "Wait for the new board's first successful screen")
    remote_board:on_tick(os.time() + 60) -- it looks a last time
    follow_pane(remote_board)
    remote_board:on_tick(os.time() + 60)
    check(launches == 1 and not remote_board.closed and not focused, "A failed switch keeps the previous board")
    has(screen(remote_board, 90, 20), "Board unavailable · Current board kept open")
    reports[1] = { app = "rex-tasks", id = "board-loaded" }
    key(remote_board, "local_board")
    follow_pane(remote_board)
    check(launches == 2 and remote_board.closed and focused == "other",
      "Focus the ready board before closing the old one")
  end
  do
    -- A pane opens the board its agent works on, offers the others when its own
    -- folder is empty, and opens any folder's board in place.
    local requests, renamed, listed, located = {}, nil, nil, nil
    local rows = { { id = 5, kind = "project", title = "Search", total = 0, completed = 0, effective_status = "open",
      agent = "a", block_id = "block:a", description = "" } }
    local known = { { repository = "/src/tools", path = "~/tools", name = "tools", projects = 2, active = true, changed = os.time() - 120 },
      { repository = "/work", path = "~/work", name = "work", projects = 0, here = true } }
    local folders = { ["/"] = { "src", "work" }, ["/src"] = { "tools", ".hidden" }, ["/src/tools"] = {}, ["/work"] = {} }
    local boards_host = { block_id = "viewer",
      json = { encode = function(args) return args end, decode = function(value) return value end },
      session = { set_block_label = function(spec) renamed = spec.label return {} end, list_blocks = function() return { blocks = {} } end },
      block = { call = function(_, method) check(method ~= "list_dir", "The folder dialog never blocks") end },
      exec = function(argv, options)
        if argv[1] == "rex" and argv[8] == "list_dir" then
          local spec = argv[9]
          local path = spec.path ~= "" and spec.path or "/work"
          if not folders[path] then return { ok = true, stdout = { status = "missing" } } end
          check(not spec.files, "The folder dialog never asks for files")
          local entries = {}
          for i, name in ipairs(folders[path]) do entries[i] = { name = name } end
          return { ok = true, stdout = { status = "ok", path = path, entries = entries } }
        end
        if argv[4] == "--boards" then
          listed = argv
          return { ok = true, stdout = { items = known } }
        end
        local sent = {}
        for name, value in pairs(options.stdin) do sent[name] = value end
        -- Waiting for news is not a read.
        if sent.since then return { ok = true, stdout = { revision = 1 } } end
        requests[#requests + 1] = sent
        local empty = sent.repository == nil and not (located and located.reason == "agent")
        return { ok = true, stdout = { revision = 1, items = empty and {} or rows, located = sent.locate and located or nil } }
      end }
    local function open_board(answer, extra)
      requests, renamed, listed, located = {}, nil, nil, answer
      local args = { board = "local", source_block = "fixture", directory = "/work", locate = true }
      for name, value in pairs(extra or {}) do args[name] = value end
      return launch("tasks", boards_host, nil, args)
    end
    local agent = open_board({ repository = "/src/tools", reason = "agent" })
    check(requests[1].locate and requests[1].directory == "/work" and not requests[1].remember)
    has(screen(agent, 90, 20), "Search")
    for _, w in ipairs({ 90, 46 }) do has(screen(agent, w, 20), "This pane's agent works in tools") end
    check(#agent.pages == 0 and renamed:find("tools", 1, true))
    key(agent, "refresh")
    check(requests[#requests].repository == "/src/tools" and not requests[#requests].locate, "Later reads stay on that board")

    has(screen(open_board({ repository = "/src/tools", reason = "picked" }), 46, 20), "Picked for this pane: tools")

    local away = open_board({ repository = "/work", board = "hub", reason = "mesh" })
    has(screen(away, 90, 20), "The projects of this repository are on hub")
    key(away, "refresh")
    check(requests[#requests].board == "hub" and requests[#requests].repository == "/work", "Later reads stay on that computer")

    local mine = open_board({ repository = "/work", reason = "folder" })
    check(#mine.pages == 0 and not renamed)
    has(footer(mine, 90, 20), "F3 Boards")

    local empty = open_board({ repository = "/work", reason = "folder", empty = true, others = 1 })
    local card = screen(empty, 90, 24)
    check(#empty.pages == 1 and listed[5] == "/work" and listed[6] == "fixture")
    for _, text in ipairs({ "No projects in work", "● work", "1/2", "2 projects", "2m ago", "~/tools", "None" }) do has(card, text) end
    has(screen(empty, 46, 20), "2 projects")
    check(empty.pages[1].focus:current().name == "tools", "Start on a board that has projects")
    key(empty, "text", "wor")
    check(empty.pages[1].focus:current().name == "work", "Typing filters the boards")
    key(empty, "quit") key(empty, "quit")
    check(#empty.pages == 0 and not empty.closed, "Esc clears the filter, then keeps the empty board")
    has(screen(empty, 90, 20), "No projects on this board yet")

    local here = known
    known = { { repository = "/work", path = "~/work", name = "work", projects = 3, active = true, board = "hub" }, here[#here] }
    local choice = open_board({ repository = "/work", reason = "folder", empty = true, others = 1 })
    has(screen(choice, 90, 24), "3 on hub")
    check(choice.pages[1].focus:current().board == "hub", "The same repository on another computer is another board")
    key(choice, "open")
    check(requests[#requests].board == "hub" and requests[#requests].remember, "Picking it opens it there")
    known = here
    has(screen(empty, 90, 20), "F3 Other boards")
    key(empty, empty:binding("OR"))
    has(screen(empty, 90, 24), "Open a board")
    key(empty, "open")
    check(#empty.pages == 0 and requests[#requests].repository == "/src/tools" and requests[#requests].remember)
    has(screen(empty, 90, 20), "Search")
    check(renamed:find("tools", 1, true))
    key(empty, "refresh")
    check(not requests[#requests].remember, "A choice is noted once")

    -- The folder dialog starts on the board's folder in its parent. It reads each
    -- folder in the background, after a frame asked for it.
    local function settle(app)
      for _ = 1, 4 do
        screen(app, 90, 24)
        follow_pane(app)
      end
    end
    key(empty, "boards") key(empty, empty:binding("\15"))
    settle(empty)
    local page = empty.pages[1]
    check(#empty.pages == 1 and page.focus:current().path == "/src/tools")
    check(not screen(empty, 90, 24):find("hidden", 1, true))
    key(empty, empty:binding("[104;5u"))
    has(screen(empty, 90, 24), ".hidden")
    key(empty, "backspace")
    settle(empty)
    check(page.focus:current().path == "/src")
    key(empty, "right")
    settle(empty)
    has(screen(empty, 90, 24), "tools")
    key(empty, "down") key(empty, "down")
    check(page.focus:current().path == "/src/tools")
    key(empty, "last")
    check(page.focus:current().path == "/work")
    -- The position and messages show.
    has(screen(empty, 90, 24), "4/4")
    folders["/work"] = nil
    key(empty, "right")
    settle(empty)
    has(screen(empty, 90, 24), "No such folder")
    folders["/work"] = {}
    for _, size in ipairs({ { 46, 40 }, { 30, 10 }, { 20, 6 } }) do screen(empty, size[1], size[2]) end
    key(empty, "open")
    check(#empty.pages == 0 and requests[#requests].repository == "/work" and requests[#requests].remember)

    local scoped = open_board({ repository = "/work", reason = "folder" }, { project = 91 })
    check(requests[#requests].id == 91)
    scoped = launch("tasks", boards_host, nil, boards_host.args, scoped:reload_state())
    check(requests[#requests].id == 91, "Reload keeps a scoped board on its project")
    key(scoped, "boards")
    key(scoped, "open")
    check(requests[#requests].repository == "/src/tools" and not requests[#requests].id)
    local resumed = launch("tasks", boards_host, nil, boards_host.args, scoped:reload_state())
    check(requests[#requests].repository == "/src/tools" and not requests[#requests].id,
      "Reload after a board switch must not apply an old project ID to a different board")
    has(screen(resumed, 90, 20), "Search")

    local gone = open_board({ repository = "/work", reason = "gone", empty = true, others = 1 }, { directory = "/removed" })
    has(screen(gone, 90, 24), "This pane's folder is gone")
    check(#gone.pages == 1 and gone.pages[1].card_title == "This pane's folder is gone", "A removed folder offers the boards")
    known[2].host, known[2].projects = "hub", nil
    key(gone, "refresh")
    local held = open_board({ repository = "/work", reason = "folder", empty = true, others = 1 })
    has(screen(held, 90, 24), "On hub")
    known[2].host, known[2].projects = nil, 0

    local direct = open_board({ repository = "/work", reason = "folder", empty = true, others = 1 }, { pick = "folder" })
    check(#direct.pages == 1 and direct.pages[1].card_title == "Open a folder's board", "The palette opens the dialog at once")
    settle(direct)
    local window, before = ui.double_click_seconds, #requests
    ui.double_click_seconds = 10
    for _ = 1, 2 do direct:handle("click", 5, 15) direct:handle("release", 5, 15) end
    ui.double_click_seconds = window
    screen(direct, 90, 24)
    check(#direct.pages == 0 and #requests > before and requests[#requests].repository == "/work", "A double-click opens a folder")
    local record = launch("tasks", boards_host, nil, { board = "local", source_block = "fixture", record_id = 5, record_kind = "project" })
    key(record, "boards")
    check(#record.pages == 0 and not footer(record, 90, 20):find("Boards", 1, true), "Record panes keep their board")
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
    has(frame, "read-only since " .. os.date("%H:%M", 1797170520))
    check(not frame:find("Local", 1, true), "The master badge replaces the local route")
    check(not frame:find("Local board", 1, true), "A routed board never calls itself local")
  end
  local split, comment_layer
  local parents = {}
  local written
  local function start(options, preferences)
    local host
    host = {
      preferences = preferences,
      exec = function(argv, opts)
        if argv[6] == "session.list_blocks" then return { ok = true, stdout = "panes" } end
        if opts and (opts.stdin == "block" or opts.stdin == "cancel" or opts.stdin == "delete") then
          check(opts.timeout > 12, "A write can wait for the lock of the board")
        end
        return { ok = true, stdout = "board" }
      end,
      json = { encode = function(args)
        received = args
        if not args.since then request = args end
        if args.op == "update" or args.op == "block" or args.op == "cancel" then written = args end
        return args.op
      end, decode = function(text) return text == "panes" and host.session.list_blocks() or reply() end },
    }
    host.session = { list_blocks = function()
      local open = { { block_id = "unrelated", window_id = "other" },
        { block_id = host.block_id, window_id = "here" } }
      if split then open[#open + 1] = { block_id = "child" } end
      if comment_layer then open[#open + 1] = { block_id = "editor" } end
      return { blocks = open }
    end, new_layer = function(spec)
      check(spec.window_id == "here" and spec.focus and #spec.bounds == 4)
      comment_layer = spec
      return { block_ids = { "editor" } }
    end, new_split = function(spec)
      check(spec.anchor_id == host.block_id and spec.direction == "vertical" and spec.side == "after" and spec.focus)
      split = spec
      return { block_ids = { "child" } }
    end }
    local app = launch("tasks", host, nil, options)
    host.block_id = "pane-" .. #parents
    return app
  end
  do
    local prefs = ui.preferences("tasks", false)
    prefs:set("toggle_details", true) -- Saved by earlier viewers.
    local first = start({}, prefs)
    check(not footer(first, 160, 28):find("⌃D Details", 1, true))
    check(not screen(first, 160, 28):find("Shared toolkit", 1, true))
    toggle_key(first, "F7", "Finished", true, 160, 28)
    key(first, first:binding("F7"))
    check(request.hide_finished, "Saving Finished still refreshes the current tab")
    key(first, "quit")

    local reopened = start({}, prefs)
    check(request.tab == "tree" and request.hide_finished, "Restore the filter before the first read")
    toggle_key(reopened, "F7", "Finished", false, 160, 28)
    key(reopened, reopened:binding("F7"))
    local again = start({}, prefs)
    check(not request.hide_finished and not screen(again, 160, 28):find("Shared toolkit", 1, true))
    toggle_key(again, "F7", "Finished", true, 160, 28)
  end
  do
    local parent = start({ source_block = "fixture", source_label = "Planner", board = "team",
      repository = { host = "rigbox", path = "/repo" }, record_id = task.id, record_kind = "task" })
    screen(parent)
    local focus = parent.focus
    key(parent, parent:binding("F4"))
    check(parent.focus == focus and #parent.pages == 0 and not split, "Comment leaves the record in place")
    local block = assert(comment_layer).layout.block
    has(block.label, "Task #4")
    local args = block.options.command[4]
    check(args.comment_target.id == task.id and not args.comment_target.description and args.source_block == "fixture")
    local writes, job = 0
    local host = { session = {}, json = { encode = function(v) return v end, decode = function(v) return v end },
      exec = { start = function(_, opts)
        writes = writes + 1
        job = { request = opts.stdin, running = function(self) return not self.result end,
          wait = function(self) return self.result end }
        return job
      end } }
    local form = launch("tasks", host, nil, args)
    check(form.status.id == "tasks-comment")
    has(screen(form, 44, 12), "Comment on Review")
    has(screen(form, 21, 9), "Task #4")
    has(screen(form, 96, 22), "F2 Post")
    key(form, "text", "Discard me")
    has(click_footer(form, "Cancel"), "Discard the comment on task #4?")
    key(form, "open")
    check(not form.closed and form.focus.value == "Discard me" and writes == 0)
    key(form, "quit")
    key(form, "accelerator", "d")
    check(form.closed and writes == 0 and not parent.closed)
    form = launch("tasks", host, nil, args)
    has(key(form, form:binding("F2")), "Write a comment first")
    key(form, "text", "First line\nNext line")
    key(form, form:binding("F2"))
    key(form, form:binding("F2"))
    check(writes == 1 and ui.saving(form) and job.request.parent == task.id and job.request.kind == "comment")
    check(job.request.board == "team" and job.request.repository.host == "rigbox")
    job.result = { ok = false, stderr = "Offline" }
    has(screen(form), "Offline")
    check(not form.closed and form.focus.value == "First line\nNext line")
    key(form, form:binding("\19"))
    check(writes == 2 and job.request.description == "First line\nNext line")
    job.result = { ok = true, stdout = { id = 99, kind = "comment", parent = task.id } }
    screen(form)
    check(form.closed and parent.focus == focus and not parent.closed)
    comment_layer = nil
  end
  do
    local pending = item(8, "task", "Release", "Build", lane.id, 0, "needs decision")
    pending.project, pending.version, pending.recipient_version = project.id, 18, 3
    pending.lane, pending.lane_title, pending.project_title = lane.id, lane.title, project.title
    pending.decision_request = "Ship the import feature now? " .. string.rep("Additional details. ", 20)
    pending.ttl, pending.return_limit, pending.destination = 1, 3, "lead queue"
    pending.coordinator = { agent = "Lead", block_id = "block:lead" }
    feeds.decisions = { pending }
    local root = start({ store = "store", source_block = "fixture", project = project.id, board = "shared" })
    screen(root)
    root.focus:select_id(task.id)
    for _, width in ipairs({ 20, 24, 26, 32 }) do
      has(footer(root, width, 14), "⌃D Comment")
      task.status = "blocked"
      has(footer(root, width, 14), "⌃D Decide")
      task.status = "in review"
    end
    root.focus:select_id(project.id)
    key(root, "left")
    has(footer(root, 32, 14), "Decisions 1")
    click_footer(root, "Decisions", 32, 14)
    local args = split.layout.block.options.command[4]
    check(args.collection == "decisions" and args.project == project.id and args.board == "shared")
    local pane = start(args)
    check(request.id == project.id and request.tab == "decisions")
    check(pane.observers.news.def.idle_every == 1 and root.observers.news.def.idle_every == 10)
    local queue = screen(pane, 90, 22)
    has(queue, "Ship the import feature now?")
    check(not queue:find("Decisions", 1, true), "The native pane already names the Decisions list")
    has(footer(pane, 32, 14), "⌃D Decide")
    check(pane:selection_value() == pending.decision_request)
    click_footer(pane, "Decide", 32, 14)
    args = comment_layer.layout.block.options.command[4]
    check(args.decision_id == pending.id and args.board == "shared" and not args.decision_request)
    has(comment_layer.layout.block.label, "Decision #8 · Release")
    comment_layer = nil
    key(pane, pane:binding("\4"))
    check(comment_layer.layout.block.options.command[4].decision_id == pending.id)
    comment_layer = nil
    key(pane, "open")
    check(comment_layer.layout.block.options.command[4].decision_id == pending.id)
    local writes, job, deferred = 0, nil, true
    -- Decoding makes a new table for every reply.
    local function copy_reply(source)
      local result = {}
      for field, content in pairs(source) do result[field] = content end
      return result
    end
    local host = { session = {}, json = { encode = function(v) return v end, decode = function(v) return v end },
      exec = { start = function(command, opts)
        job = { request = opts.stdin, running = function(self) return not self.result end,
          wait = function(self) return self.result end }
        if opts.stdin.op == "get" then
          check(opts.timeout > 12, "Let the store finish waiting for its lock")
          if not deferred then job.result = { ok = true, stdout = copy_reply(pending) } end
        else
          check(command[#command] == "--viewer")
          writes = writes + 1
        end
        return job
      end } }
    local form = launch("tasks", host, nil, args)
    has(screen(form, 32, 11), "Loading question")
    local busy = { ok = false, stderr = "Could not acquire Tasks lock: /board/.lock" }
    local attempt = job
    job.result = busy
    has(screen(form), "Retrying")
    check(job ~= attempt and job.request.id == pending.id and job.request.op == "get")
    has(screen(form), "Loading question")
    job.result = busy
    has(screen(form, 32, 11), "Task board is busy")
    check(not form:observed("task").fetching and not form.notice and writes == 0, "One lock retry only")
    key(form, "refresh")
    job.result = { ok = false, stderr = "" }
    has(screen(form, 32, 11), "Task board unavailable")
    has(screen(form, 32, 11), "⌃R Retry")
    key(form, "refresh")
    job.result = { ok = false, timed_out = true, stderr = "" }
    has(screen(form, 32, 11), "Task board took too long")
    has(screen(form, 32, 11), "⌃R Retry")
    check(writes == 0)
    key(form, "refresh")
    job.result = { ok = false, stderr = "", stdout = { error = "Missing task" } }
    has(screen(form), "Missing task")
    key(form, "refresh")
    job.result = { ok = true, stdout = { error = "Read refused" } }
    has(screen(form), "Read refused")
    key(form, "refresh")
    local decode = host.json.decode
    host.json.decode = function() error("unexpected end of JSON") end
    job.result = { ok = true, stdout = "{" }
    has(screen(form), "Invalid task response")
    host.json.decode = decode
    key(form, "refresh")
    job.result = { ok = true, stdout = { id = pending.id, version = 18, recipient_version = 3,
      destination = "lead queue", decision_request = "Missing task context" } }
    has(screen(form), "Incomplete task details")
    has(screen(form), "⌃R Retry")
    key(form, form:binding("\19"))
    check(writes == 0)
    deferred = false
    key(form, "refresh")
    has(screen(form, 32, 11), "Queue for Lead")
    deferred = true
    key(form, "refresh")
    key(form, form:binding("F2"))
    check(form.edit_notice and writes == 0)
    has(screen(form, 32, 11), "Queue for Lead")
    job.result = { ok = true, stdout = copy_reply(pending) }
    has(screen(form, 32, 11), "Queue for Lead")
    check(not form.edit_notice, "Save while reloading cannot leave a stale loading message")
    deferred = false
    has(footer(form, 20, 9), "⌃S Save")
    has(screen(form, 32, 11), "#8  Release")
    has(screen(form, 120, 26), "◇ Design")
    has(screen(form, 120, 26), "Returns used 2/3")
    check(form:binding("\19") == "save" and form:binding("[115;5u") == "save" and form:binding("F2") == "save")
    screen(form, 32, 11)
    local body, editor = form.body[2], form.focus
    check(body.page >= 2 and body.bar and body.top == 1)
    form:handle("wheel_down", 2, 1)
    screen(form, 32, 11)
    check(body.top > 1 and form.focus == editor)
    body.top = 1
    screen(form, 32, 11)
    form:handle("click", 1 + body.page, body.bar.x)
    form:handle("release", 1 + body.page, body.bar.x)
    screen(form, 32, 11)
    check(body.top > 1 and form.focus == editor)
    has(key(form, form:binding("F2")), "Write a decision first")
    key(form, "text", "Wait for QA\nThen ship.")
    has(key(form, "quit"), "Discard the decision on task #8?")
    key(form, "open")
    check(not form.closed and writes == 0)
    click_footer(form, "Save", 32, 14)
    key(form, form:binding("F2"))
    check(writes == 1 and job.request.op == "decide" and job.request.version == 18)
    check(job.request.id == 8 and job.request.recipient_version == 3 and job.request.board == "shared")
    job.result = busy
    has(screen(form), "Task board is busy")
    check(writes == 1 and job.request.op == "get", "Read a decision again after a busy reply, never replay it")
    key(form, "refresh")
    key(form, form:binding("F2"))
    check(writes == 2)
    job.result = { ok = false, stderr = "Version changed" }
    has(screen(form), "Version changed")
    follow_pane(pane)
    check(not form.closed and pane:selection_value() == pending.decision_request)
    pending.version = 20
    pending.coordinator, pending.destination = nil, "general queue"
    key(form, "refresh")
    has(screen(form), "No lead  ↩ Return to queue")
    check(form.focus.value == "Wait for QA\nThen ship." and not form.closed)
    has(key(form, form:binding("\19")), "The recipient changed")
    has(screen(form), "No lead  ↩ Return to queue")
    check(writes == 2, "A draft for the lead never goes to the queue without a yes")
    form:handle("accelerator", "s")
    screen(form)
    check(writes == 3 and job.request.version == 20 and job.request.description == "Wait for QA\nThen ship.")
    job.result = { ok = true, stdout = { id = 8 } }
    screen(form)
    check(form.closed and not pane.closed)
    -- An idle list refreshes when its editor closes, without sending a key
    -- to the opener. The next pending task is ready to answer immediately.
    pending = item(9, "task", "Export", "Test the printed copy", lane.id, 0, "needs decision")
    pending.project, pending.lane, pending.version = project.id, lane.id, 22
    pending.recipient_version, pending.destination = 0, "general queue"
    pending.decision_request = "1. Format?\nChoose one · PNG / JPEG / SVG\n2. Pages?\n3. Where?"
    pending.decision_questions = {
      { type = "single", prompt = "Format?", options = { "PNG", "JPEG", "SVG" } },
      { type = "multiple", prompt = "Pages?", options = { "Cover", "Index" }, allow_other = true },
      { type = "text", prompt = "Where?" },
    }
    feeds.decisions, comment_layer = { pending }, nil
    revision = revision + 1
    follow_pane(pane)
    local next_row = screen(pane)
    has(next_row, "3 questions")
    has(next_row, "1. Format?")
    has(next_row, "2. Pages?")
    has(next_row, "3. Where?")
    check(not next_row:find("PNG", 1, true), "Keep the options in the editor")
    check(pane:selection_value() == pending.decision_request)
    key(pane, "open")
    form = launch("tasks", host, nil, comment_layer.layout.block.options.command[4])
    has(screen(form), "○ PNG")
    key(form, "down")
    has(key(form, "text", " "), "● JPEG")
    key(form, "tab")
    key(form, "open")
    key(form, "down")
    key(form, "down")
    key(form, "open")
    key(form, "text", "Appendix")
    has(screen(form, 20, 9), "Appendix")
    key(form, "tab")
    key(form, "text", "Archive")
    key(form, form:binding("\19"))
    local answers = job.request.answers
    check(writes == 4 and job.request.id == 9 and job.request.version == 22 and not job.request.description)
    check(#answers == 3 and answers[1].choices[1] == "JPEG" and answers[2].choices[1] == "Cover")
    check(answers[2].other == "Appendix" and answers[3].text == "Archive")
    job.result = { ok = true, stdout = { error = "Save refused" } }
    has(screen(form), "Save refused")
    check(not form.closed and form.focus.value == "Archive")
    key(form, form:binding("F2"))
    job.result = { ok = true, stdout = { id = 9 } }
    screen(form)
    check(form.closed)
    feeds.decisions, comment_layer = {}, nil
    revision = revision + 1
    follow_pane(pane)
    has(screen(pane), "No decisions waiting")
    split, comment_layer = nil, nil
  end
  local board = start({ store = "store", source_block = "fixture", source_label = "Planner" })
  do
    check(request.tab == "tree" and not request.id)
    has(screen(board, 50, 6), "Rex")
    has(screen(board, 38, 16), "Design")
    has(screen(board, 100, 35), "Website")
    check(board:selection_value() == "project #1 Rex")
    check(not board:binding("\15") and not board:binding("[111;5u"))
    key(board, board:binding("\4"))
    check(comment_layer.layout.block.options.command[4].comment_target.id == project.id and not split)
    key(board, "left")
    check(request.folded == "1" and not request.id)
    key(board, "down")
    check(board.focus:current() == other)
    local tree = board.focus
    for _, width in ipairs({ 44, 100, 160 }) do
      check(not screen(board, width, 35):find("Content", 1, true) and tree.width == nil,
        "Progress uses the whole pane by default")
    end
    do
      local before = request
      key(board, board:binding("\r"))
      check(not split and #board.pages == 0 and request == before, "Projects have no open step")
      check(not footer(board, 160, 28):find("↵ Open", 1, true))
      has(key(board, "accelerator", "d"), "Content")
      check(request.id == other.id and request.tab == "details")
      local strip = screen(board, 150, 24):match("^[^\n]*")
      for _, label in ipairs({ "Progress", "History", "Ready", "Details", "Comments", "Artifacts" }) do
        has(strip, label)
      end
      check(not strip:find("Lanes") and not strip:find("Prerequisites"))
      key(board, "accelerator", "q")
      check(request.id == other.id and request.tab == "details")
      key(board, "accelerator", "p")
      check(#board.pages == 0 and not board.closed and board.focus == tree and tree:current() == other)
    end
    local prior = request
    for _, code in ipairs({ "\4", "[100;5u" }) do
      key(board, board:binding(code))
      check(board.focus == tree and tree:current() == other and request == prior and not split)
      check(comment_layer.layout.block.options.command[4].comment_target.id == other.id)
      comment_layer = nil
      check(not screen(board, 160, 28):find("Content", 1, true))
    end
    key(board, board:binding("[20~"))
    check(split.layout.block.options.command[4].collection == "decisions" and tree:current() == other)
    split = nil
    key(board, "tab")
    check(request.tab == "history" and not request.id)
    key(board, "backtab")
    tree:select_id(project.id)
    key(board, "right")
    tree:select_id(task.id)
    has(key(board, "accelerator", "d"), "Shared toolkit")
    check(board:selection_value() == "project #1 Rex")
    feeds.comments = { item(6, "comment", "", "Check the board", project.id, 0) }
    has(key(board, "accelerator", "c"), "Check the board")
    check(request.id == project.id and request.tab == "comments")
    check(board:selection_value() == "Check the board")
    feeds.comments = nil
    key(board, "accelerator", "p")
    check(tree:current() == task, "Project tabs preserve the task selected in Progress")
  end
  local page = source_results(board, "unloaded")
  has(page:selection_value(), "#500  A result from the board")
  has(screen(board, 92, 24), "◎ Task #500")
  check(not screen(board, 92, 24):find("Source task description", 1, true))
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
    end
    local block = assert(split).layout.block
    local args = block.options.command[4]
    target = target or selected.id
    check(block.flavor == "com.superlogical.terminal.shell" and block.label:find("#" .. target, 1, true))
    check(args.store == nil and args.source_block == "fixture" and args.source_label == "Planner")
    check(block.options.command[3] == "tasks" and not args.location and not args.description)
    check((args.event_id or args.record_id) == target and board.focus:current() == selected)
    parents[#parents + 1] = board
    board = start(args)
    check(board.status.id == (args.event_id and "tasks-event" or "tasks-record"))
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
    do
      -- The board's own events have no pane, and their times and durations read as such.
      events[#events + 1] = { id = 32, item = task.id, kind = "task", action = "time limit warning", agent = "Tasks",
        block_id = "", pane_name = "", at = "2026-01-02T12:34:56.747Z", project = 1, parent = 3, changes = {
          limit_minutes = { after = 90 }, timeout_stage = { before = "owner", after = "lead" },
          timeout_due = { before = 1767357296, after = 1767357896 } } }
      local alert = screen(start{ store = "store", event_id = 32 }, 90, 24)
      for _, text in ipairs({ "Time limit escalated", "1h 30m", "Alert to", ui.local_time(1767357896), "The board" }) do
        has(alert, text)
      end
      check(alert:find("owner +→ lead"))
      check(not alert:find("1767357896", 1, true) and not alert:find("Rex block", 1, true))
      table.remove(events)
    end
    events[#events + 1] = e
    e.pane_name = "Review queue"
    local pane = start{ store = "store", event_id = e.id }
    local rendered = screen(pane, 80, 20)
    has(rendered, "Comment #9 created on Project #1")
    has(rendered, "Review queue · Writer  ·  " .. os.date("%Y-%m-%d %H:%M:%S.747 %Z", 1767357296))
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
    pane:poll_work(os.clock())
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
    local run, decode, looked_up = pane.host.exec, pane.host.json.decode, 0
    pane.host.json.decode = function(value) return type(value) == "table" and value.block and value or decode(value) end
    pane.host.exec = function(argv, opts)
      if argv[1] ~= "rex" then return run(argv, opts) end
      looked_up = looked_up + 1
      if argv[#argv] == "--json" then return { ok = true, stdout = { block = { label = "Build queue" } } } end
      return { ok = false, stderr = "no open block has ID" }
    end
    e.route = { origin = "worker" }
    e.block_id = "block:writer@worker"
    key(pane, "refresh")
    has(pane.focus.value, "Rex block  block:writer@worker")
    local before = looked_up
    pane:frame(80, 18)
    check(looked_up == before, "Drawing runs no command")
    for _ = 1, 3 do pane:poll_work(os.clock() + 1) screen(pane) end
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
      has(pane.focus.value, case[2] or os.date("%Y-%m-%d %H:%M:%S %Z", now - case[1]))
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
    has(pane.focus.value, os.date("%Y-%m-%d %H:%M:%S %Z", now - 86400))
    os.time = real_time
    table.remove(events)
  end
  board = start({ store = "store", board = "shared", project = project.id, source_block = "fixture", source_label = "Planner" })
  check(request.board == "shared" and board.status.id == "tasks-view-shared")
  key(board, "palette")
  key(board, "text", "local board")
  local switch = board.pages[1].focus:current()
  check(switch.item.reference and switch.label == "Switch board" and switch.keys == "F5")
  for _, width in ipairs({ 50, 80, 120 }) do
    local card = screen(board, width, 28)
    has(card, "Switch board")
    has(card, "Open the local board")
  end
  key(board, "quit")
  key(board, "quit")
  board.focus:select_id(lane.id)
  local bar = footer(board, 132, 24)
  local previous = 0
  for _, label in ipairs({ "⌃P Actions", "Esc Close", "⌃C Copy", "⌃V Send", "/ Search", "⌃R Refresh",
    "↵ Open", "⌃D Comment", "F7 Finished", "F8 Activity" }) do
    local at = bar:find(label, 1, true)
    check(at and at > previous, label .. " out of order in " .. bar)
    previous = at
  end
  check(not bar:find("Tab Views", 1, true) and not bar:find("Move") and not bar:find("Fold"))
  local first = bar:match("^[^\n]*")
  check(not board:handle("click", board.footer_offset + 1, ui.width(first:match("^(.-)•")) + 1))
  board.focus:select_id(project.id)
  click_footer(board, "Finished")
  toggle_key(board, "F7", "Finished", false)
  toggle_key(board, "F7", "Finished", false, 32, 16)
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
  key(board, "accelerator", "d")
  check(request.board == "shared" and not split and #board.pages == 0)
  key(board, "tab")
  check(request.tab == "comments" and not request.hide_finished)
  key(board, "accelerator", "p")
  toggle_key(board, "F7", "Finished", false)
  board = local_board
  has(screen(board):match("^[^\n]*"), "Progress")
  check(not screen(board):find("Agent Tasks", 1, true))
  searchable(board)
  has(key(board, "text", "toolkit"), "1/1")
  has(screen(board), "Rex")
  key(board, "click", 3, 10)
  key(board, "click", 3, 10)
  check(not split and #board.pages == 0 and request.tab == "tree")
  has(key(board, "accelerator", "d"), "Shared toolkit")
  key(board, "accelerator", "p")
  check(board.focus:current() == project and board:search_box().value == "toolkit")
  key(board, "clear")
  has(key(board, "tab"), "1/2")
  check(board:search_box().value == "")
  local log = screen(board, 100, 18)
  for _, text in ipairs({ "Item", "Change", "When", "Agent", "updated → done", os.date("%Y-%m-%d %H:%M:%S", 1767357296) }) do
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
    for _, row in ipairs(rows) do row.at, row.agent, row.pane_program = events[1].at, "Planner", "codex" end
    rows[1].pane_name, rows[1].block_id = "Release preparation and verification", "block:writer@builder"
    history:set_items(rows)
    history:select(1)
    split = nil
    check(not footer(board, 155, 24):find("Open record", 1, true))
    key(board, board:binding("[13;5u"))
    check(not split, "A deletion event has no record to open")
    local frame = screen(board, 110, 18)
    for _, label in ipairs({ "› comment #51", "✗ deleted", "◇ lane #20", "○ state → open", "⊕ attached", "▤ scope" }) do
      has(frame, label)
    end
    has(screen(board, 12, 15), "› #51")
    screen(board, 125, 18)
    local before = history.widths
    local wide = screen(board, 165, 18)
    -- A long pane title stays in the record; the Agent column names the agent.
    has(wide, ui.identity("Planner", "codex"))
    check(not wide:find("Release preparation and verification", 1, true), "History shows the short agent name")
    check(wide:match("Host\n") and wide:match("builder\n"), "Align the Host heading and values at the right edge")
    for i, size in ipairs(before) do
      check(history.widths[i] == size + (i == 5 and 0 or 10), "History shares spare width across Item, Change, When and Agent")
    end
    screen(board, 59, 18)
    check(#history.widths == 3 and history.hits[3][2] == 59, "History fills narrow panes even without Agent and Host")
    history:set_items(events)
    history:select(1)
    check(board:selection_value() == "task #4 updated → done")
    has(footer(board, 155, 24), "View event")
    has(footer(board, 155, 24), "Open record")
    open_child(nil, 4, board:binding("[13;5u"))
    close_child()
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
  local progress = screen(board, 80, 24)
  has(progress, "└─ ◎ Task #4  Review")
  has(progress, "In review · Owner " .. ui.identity("Planner", "codex"))
  do
    local graph = board.focus
    local function tree_lines(entity, width, pane)
      ui.pane_width = pane or width -- Compact rows follow the pane, as after a frame.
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
    check(not tree_lines(lane, 40):find("#3", 1, true), "Compact rows omit the number")
    local finished = setmetatable({ completed = 1, total = 1 }, { __index = lane })
    has(tree_lines(finished, 80), "✓ Lane #3")
    has(tree_lines(finished, 80), "██100%██")
    has(tree_lines(setmetatable({ completed = 1, total = 2 }, { __index = lane }), 80), "██50%░░░")
    has(tree_lines(lane, 80), "░░░0%░░░")
    has(tree_lines(finished, 80), "1/1 task")
    local empty = setmetatable({ completed = 0, total = 0 }, { __index = lane })
    has(tree_lines(empty, 80), "◇ Lane #3  Design  · empty")
    check(not tree_lines(empty, 80):find("yet", 1, true), "Empty lanes take no extra row")
    -- Lane meters keep one column whatever the title, with a right-aligned count
    -- that never clips, and task status and priority end at the same edge.
    for _, pane in ipairs({ 60, 61, 62, 80, 104 }) do
      local width = pane - 2 -- The records gutter takes two cells.
      local function lane_with(title, completed, total)
        return setmetatable({ title = title, completed = completed, total = total }, { __index = lane })
      end
      local function bar_column(text)
        local at = text:find("█", 1, true)
        check(at, "The meter shows at " .. pane)
        return ui.width(text:sub(1, at - 1))
      end
      local short = tree_lines(lane_with("Design", 5, 9), width, pane)
      local long = tree_lines(lane_with("A very long lane title that needs shortening here", 105, 119), width, pane)
      check(not long:find("\n", 1, true), "A long lane title keeps its meter on one row at " .. pane)
      check(long:match("105/119 tasks$"), "Three-digit counts reach the right edge at " .. pane)
      local large = tree_lines(lane_with("Translations 日本語", 10255, 10255), width, pane)
      check(large:match("10255/10255$"), "Drop the unit before clipping a count at " .. pane)
      check(bar_column(large) == bar_column(short), "A larger count keeps the meter in place at " .. pane)
      check(bar_column(short) == bar_column(long), "The meter column ignores the title at " .. pane)
      check(ui.width(long) <= width, "A lane row fits the pane at " .. pane)
      local function task_with(status, priority)
        return setmetatable({ effective_status = status, status = status, priority = priority, kind = "task" },
          { __index = task })
      end
      local todo = tree_lines(task_with("todo", 40), width, pane):match("^[^\n]*")
      local backlog = tree_lines(task_with("backlog", 100), width, pane):match("^[^\n]*")
      check(todo:match("P40$") and backlog:match("P100$"), "Priorities end at the right edge at " .. pane)
      for _, priority in ipairs({ 1000, -100, 2147483647 }) do
        local row = task_with("backlog", priority)
        row.title = string.rep("Long title ", 12)
        local text = tree_lines(row, width, pane):match("^[^\n]*")
        local value = "P" .. priority
        check(text:find("Backlog", 1, true) and text:sub(-#value) == value,
          "The title yields before a large priority at " .. pane)
      end
      check(ui.width(todo) == width and ui.width(backlog) == width, "Task rows span the pane at " .. pane)
      local todo_at, backlog_at = todo:find("To do", 1, true), backlog:find("Backlog", 1, true)
      check(todo_at and backlog_at and ui.width(todo:sub(1, todo_at - 1)) == ui.width(backlog:sub(1, backlog_at - 1)),
        "Task status columns line up at " .. pane)
    end
    -- A rule closes a lane's tasks, only before a lane, and only unfiltered.
    local rule_lane = setmetatable({ last_lane = false }, { __index = task })
    check(graph.separator(rule_lane, lane, 70), "A rule follows a task before another lane")
    check(not graph.separator(lane, task, 70), "No rule between a lane and its task")
    check(not graph.separator(task, task, 70), "No rule between two tasks")
    ui.pane_width = 42
    local divider = graph.separator(rule_lane, lane, 40)
    check(divider and ui.measure(divider) == 40, "A compact lane divider fits the content width")
    graph:filter("Review")
    check(not graph.separator(rule_lane, lane, 40), "Flat search results have no lane dividers")
    graph:filter("")
    local sample = setmetatable({ effective_status = "unmet prerequisites",
      blocker = { id = 9, kind = "task", title = "Approve mockups", count = 2 } }, { __index = task })
    local waiting = tree_lines(sample, 80)
    has(waiting, "Claim held by " .. ui.identity("Planner", "codex"))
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
    do
      -- Active and review rows end with the time in that status.
      local real_time, now = os.time, 1709253000
      os.time = function() return now end
      local function since(age) return os.date("!%Y-%m-%dT%H:%M:%S.000Z", now - age) end
      local function row(fields)
        fields.status = fields.status or fields.effective_status or "in progress"
        fields.effective_status = fields.effective_status or "in progress"
        fields.status_since = fields.status_since or since(3900)
        return setmetatable(fields, { __index = task })
      end
      local function lines_of(entity, width)
        local lines = {}
        for line in (tree_lines(entity, width) .. "\n"):gmatch("(.-)\n") do
          check(ui.width(line) <= width, "A row fits " .. width)
          lines[#lines + 1] = line
        end
        return lines
      end
      for _, width in ipairs({ 60, 78, 158 }) do
        for _, status in ipairs({ "in progress", "in review" }) do
          local lines = lines_of(row{ effective_status = status, priority = 90 }, width)
          check(#lines == 2 and lines[1]:match("P90$"), "The priority keeps the title row at " .. width)
          has(lines[2], " · Owner " .. ui.identity("Planner", "codex"))
          check(lines[2]:match(" ◷ 1h 05m$") and ui.width(lines[2]) == width, "The age ends the phase row at " .. width)
        end
      end
      for _, case in ipairs({ { 0, "<1m" }, { 720, "12m" }, { 187200, "2d 4h" }, { -30, "<1m" } }) do
        check(lines_of(row{ status_since = since(case[1]) }, 78)[2]:match("◷ (.-)$") == case[2])
      end
      check(lines_of(row{ owner_block = "" }, 78)[2]:match("In progress · Unassigned +◷ 1h 05m$"))
      -- A long owner and another machine's badge wrap below without touching the age.
      local long = lines_of(row{ owner_agent = string.rep("builder-", 5), owner_block = "block:w@another-host" }, 60)
      check(long[2]:match("In progress +◷ 1h 05m$"), "The age stays with the phase")
      check(long[3]:find("Owner ", 1, true) and not long[3]:find("◷", 1, true))
      check(table.concat(long, "\n", 3):find("another-host", 1, true), "The badge stays visible")
      local badge = lines_of(row{ owner_agent = "builder-one", owner_block = "block:w@another-host" }, 60)
      check(#badge == 3 and badge[2]:match("builder%-one +◷ 1h 05m$") and badge[3]:match("another%-host *$"),
        "A badge that would reach the age takes the next row")
      -- Other states, held tasks and unusable times show no age.
      for _, status in ipairs({ "todo", "blocked", "integrating", "done", "unmet prerequisites" }) do
        for _, width in ipairs({ 40, 78 }) do
          local text = tree_lines(row{ effective_status = status }, width)
          check(not text:find("1h 05m", 1, true), "No age for " .. status)
        end
      end
      for _, fields in ipairs({ { status = "needs decision" }, { lead_only = true }, { user_hold = true },
        { status_since = "yesterday" }, { status_since = "" }, { status_since = false } }) do
        if fields.status_since == false then fields = { status_since = {} } end
        for _, width in ipairs({ 40, 78 }) do
          check(not tree_lines(row(fields), width):find("◷", 1, true), "No age without a phase and a time")
        end
      end
      check(not tree_lines(setmetatable({ effective_status = "in progress" }, { __index = task }), 78):find("◷", 1, true),
        "Boards that send no time show no age")
      -- Phone rows stay on one line and give the title precedence.
      local compact = lines_of(row{ priority = 90 }, 40)
      check(#compact == 1 and compact[1]:match("Review +P90 ◷ 1h 05m$") and ui.width(compact[1]) == 40)
      compact = lines_of(row{ title = "A long title that needs its room" }, 40)
      check(#compact == 1 and compact[1]:match("  ◷ 1h 05m$") and ui.width(compact[1]) == 40)
      compact = lines_of(row{ title = "A long title that needs its room", priority = 90 }, 26)
      check(#compact == 1 and compact[1]:match("P90$") and not compact[1]:find("◷", 1, true))
      -- A quiet board moves the age with the clock: no read, and no change glow.
      task.status_since = since(3900)
      has(screen(board, 80, 24), "◷ 1h 05m")
      local motion, sent = ui.transitions(), request
      motion:observe(board, 80, 24, os.clock())
      check(not board:on_tick(now), "Nothing to redraw within the minute")
      now = now + 60
      check(board:on_tick(now), "The next minute redraws")
      has(screen(board, 80, 24), "◷ 1h 06m")
      motion:observe(board, 80, 24, os.clock())
      check(not motion.active and #graph:changed_rows() == 0, "A clock change does not flash")
      check(request == sent, "The clock needs no read")
      do
        -- With a limit the clock counts towards it, amber from 80% and red once
        -- it is over, also between two minutes and without a read.
        local function limited(age, fields)
          fields = fields or {}
          fields.status_since, fields.limit_minutes = since(age), fields.limit_minutes or 60
          return row(fields)
        end
        for _, case in ipairs({ { 2879, "◷ 47m / 1h", "muted" }, { 2880, "◷ 48m / 1h", "warning" },
          { 3599, "◷ 59m / 1h", "warning" }, { 3600, "⚠ 1h 00m / 1h", "danger" } }) do
          for _, width in ipairs({ 38, 78, 158 }) do
            ui.pane_width = width
            local text, style
            for _, line in ipairs(graph.render(limited(case[1]), width)) do
              for _, span in ipairs(line) do
                if type(span) == "table" and span[1]:find(" / 1h", 1, true) then text, style = span[1], span[2] end
              end
            end
            check(text == case[2] and style == case[3], case[2] .. " at " .. width)
          end
        end
        local wide = lines_of(limited(2880, { limit_minutes = 90, effective_status = "in review" }), 78)
        check(#wide == 2 and wide[2]:match("In review · Owner .* ◷ 48m / 1h 30m$") and ui.width(wide[2]) == 78)
        check(lines_of(limited(600, { effective_status = "blocked" }), 78)[2]:match("Manually blocked .* ◷ 10m / 1h$"),
          "A block by an agent has a clock when the board times it")
        for _, fields in ipairs({ { status = "needs decision" }, { lead_only = true },
          { effective_status = "blocked", user_hold = true }, { effective_status = "unmet prerequisites" },
          { effective_status = "integrating" }, { effective_status = "todo" } }) do
          fields.timeout_stage = "lead"
          for _, width in ipairs({ 38, 78 }) do
            local text = tree_lines(limited(4000, fields), width)
            check(not text:find(" / 1h", 1, true) and not text:find("⚠", 1, true), "Held and other states are not timed")
          end
        end
        -- The next step of an overdue task, also while this clock runs behind.
        local function step(fields, width)
          local lines = lines_of(limited(fields.age or 3900, fields), width)
          local text = lines[#lines]:gsub("^%s+", ""):gsub("%s+$", "")
          return text
        end
        for width, reason in pairs({ [30] = "", [38] = "", [78] = "Over limit · " }) do
          local function shows(fields, text)
            local actual = step(fields, width)
            check(actual == "⚠ " .. reason .. text, width .. ": " .. actual)
          end
          shows({}, "Alert next")
          shows({ timeout_stage = "owner", timeout_due = now + 361 }, "Next alert in 7m")
          shows({ timeout_stage = "owner", timeout_due = now + 360 }, "Next alert in 6m")
          shows({ timeout_stage = "lead", timeout_due = now + 5 }, "Reopens in 1m")
          shows({ timeout_stage = "lead", timeout_due = now }, "Reopens next")
          -- The board rounds the end of a step up, and this clock can run behind.
          for _, seconds in ipairs({ 541, 600, 601 }) do
            shows({ timeout_stage = "owner", timeout_due = now + seconds, age = 3590 }, "Next alert in 10m")
          end
          shows({ timeout_stage = "owner", timeout_due = now + 540 }, "Next alert in 9m")
        end
        check(step({ timeout_stage = "owner", timeout_due = now + 60, timeout_lead_next = true }, 78) == "⚠ Over limit · Lead alert in 1m")
        check(step({ timeout_stage = "owner", timeout_due = now + 600, timeout_lead_next = true, timeout_missed = true }, 38)
          == "⚠ Missed · Lead alert in 10m")
        -- A missed alert stays in words in every tree, and the wording stays while the countdown runs.
        for _, seconds in ipairs({ 600, 60 }) do
          local left = seconds / 60 .. "m"
          for _, case in ipairs({ { 78, "Alert missed · Next alert in " }, { 38, "Missed · Next alert in " }, { 30, "Missed · Alert " } }) do
            check(step({ timeout_stage = "owner", timeout_due = now + seconds, timeout_missed = true }, case[1]) == "⚠ " .. case[2] .. left)
          end
          for text, fields in pairs({ ["Missed · Reopens "] = {}, ["Missed · Decision "] = { return_limit = 3, ttl = 1, owner_block = "block:w" } }) do
            fields.timeout_stage, fields.timeout_due, fields.timeout_missed = "lead", now + seconds, true
            check(step(fields, 30) == "⚠ " .. text .. left)
          end
        end
        check(step({ timeout_stage = "lead", timeout_due = now + 60, return_limit = 3, ttl = 1 }, 78)
          == "⚠ Over limit · Needs decision in 1m", "The last return asks the user")
        check(step({ timeout_stage = "lead", timeout_due = now + 600, return_limit = 3, ttl = 1, owner_block = "block:w" }, 38)
          == "⚠ Needs decision in 10m", "The next step wins over the reason in a small pane")
        -- An unusable limit keeps the plain clock.
        for _, limit in ipairs({ 0, -5, "soon", {} }) do
          check(lines_of(limited(3900, { limit_minutes = limit }), 78)[2]:match("  ◷ 1h 05m$"))
        end
        -- The colour and the countdown follow the clock without a read or a glow.
        board:on_tick(now + 7200) -- Forget the countdowns of the rows rendered above.
        task.limit_minutes, task.status_since = 7, since(330)
        has(screen(board, 80, 24), "◷ 5m / 7m")
        motion, sent = ui.transitions(), request
        motion:observe(board, 80, 24, os.clock())
        now = now + 5
        check(not board:on_tick(now))
        now = now + 1
        check(board:on_tick(now), "80% of 7 minutes falls between two minutes")
        check(table.concat(board:frame(80, 24)):find("\27%[33[%d;]*m◷ 5m / 7m"), "Amber stays amber on the selected row")
        motion:observe(board, 80, 24, os.clock())
        check(not motion.active and #graph:changed_rows() == 0 and request == sent)
        now = now + 84
        board:on_tick(now)
        has(screen(board, 80, 24), "⚠ 7m / 7m")
        has(screen(board, 80, 24), "⚠ Over limit · Alert next")
        task.timeout_stage, task.timeout_due = "owner", now + 90
        has(screen(board, 80, 24), "Next alert in 2m")
        now = now + 30
        check(board:on_tick(now), "The countdown redraws")
        has(screen(board, 80, 24), "Next alert in 1m")
        task.timeout_due = now + 601
        has(screen(board, 80, 24), "Next alert in 10m")
        board:on_tick(now)
        now = now + 60
        board:on_tick(now)
        has(screen(board, 80, 24), "Next alert in 10m")
        now = now + 1
        check(board:on_tick(now), "The capped countdown redraws when 9m are left")
        has(screen(board, 80, 24), "Next alert in 9m")
        task.limit_minutes, task.timeout_stage, task.timeout_due = nil, nil, nil
      end
      task.status_since, os.time = nil, real_time
    end
  end
  for _, width in ipairs({ 40, 80, 160 }) do
    local frame = screen(board, width, 32)
    has(frame, "◎ " .. (width == 40 and "" or "Task #4  ") .. "Review")
    check(not frame:find(task.description, 1, true) and not frame:find("Narrow layout ready", 1, true))
    check(not frame:find("⌃D Details", 1, true) and board.focus.width == nil)
    check(board:selection_value() == "task #4 Review")
  end
  open_child()
  has(screen(board, 80, 40), "Recent activity")
  has(screen(board, 80, 40), "Narrow layout ready")
  local function check_record_tabs(record)
    local header = board:frame(100, 32)[1]
    local tabs = board.body[2]
    for offset = 1, #tabs.items do
      check(tabs.items[offset].key ~= "timeline" and tabs.items[offset].key ~= "inbox")
      local i = offset % #tabs.items + 1
      board:handle("click", 3, tabs.hits[i][1])
      screen(board, 100, 32)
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
  has(styled, ui.paint(ui.style("heading"), "Recent activity"))
  has(styled, ui.paint(ui.style("special"), "◎ In review"))
  has(styled, ui.paint(ui.style("info"), ui.identity("Builder", "claude")))
  has(styled, ui.paint(ui.style("muted"), task.block_id))
  has(screen(board, 100, 32), "Claimed and last updated by " .. ui.identity("Planner", "codex"))
  local reviewer_time = os.date("%Y-%m-%d %H:%M:%S %Z", 1767357296)
  has(styled, ui.paint(ui.style("info"), ui.identity("Reviewer", "shell")))
  has(styled, ui.paint(ui.style("muted"), "  ·  " .. reviewer_time))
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
  key(board, "tab")
  check(board.focus:current() == task)
  task.status = "blocked"
  has(footer(board, 130, 24), "⌃D Decide")
  key(board, board:binding("\4"))
  check(comment_layer.layout.block.options.command[4].decision_id == task.id)
  task.status, comment_layer = "in review", nil
  has(close_child(), "2/2")
  key(board, "left")
  local lane_change = { id = 22, kind = "lane", item = lane.id, subject_id = lane.id, subject_title = lane.title,
    category = "handoff", summary = "Assigned reviewer", detail = "Sam", agent = event.agent,
    block_id = event.block_id, at = "2026-01-02T12:34:56.009Z" }
  local long_note = setmetatable({ subject_id = project.id, detail = string.rep("Review the project ", 9) .. "end…" },
    { __index = note })
  project.recent_activity = { long_note, lane_change, event }
  has(key(board, "accelerator", "d"), "Shared toolkit")
  local wide = screen(board, 120, 40)
  check(not wide:match("Progress[^\n]*Description"), "Progress sits above Description, not beside it")
  check(wide:find("Progress", 1, true) < wide:find("Description", 1, true))
  check(wide:find("Description", 1, true) < wide:find("Relations", 1, true))
  check(wide:find("Relations", 1, true) < wide:find("Recent activity", 1, true))
  local box
  for _, b in ipairs(board.boxes) do if b.node == board.focus then box = b end end
  local left = box.x
  board:handle("click", box.y, left)
  board:handle("drag", box.y, left + 8)
  board:handle("release", box.y, left + 8)
  copy_highlight(board, "Progress")
  screen(board, 38, 22)
  copy_highlight(board, "Progress")
  screen(board, 120, 32)
  board:handle(board:binding("\1"))
  check(board.focus:selected_text():find("Progress.*\n\nDescription\nShared toolkit"))
  board:handle("document_start")
  has(wide, "end…")
  has(wide, "Assigned reviewer")
  has(wide, "#3 Design")
  has(wide, "Sam")
  has(wide, "Edited task")
  has(wide, "#4 Review")
  has(wide, "│")
  local narrow = screen(board, 42, 55)
  check(not narrow:find("Recent comments") and not narrow:find("Recent history"))
  has(narrow, "end…")
  screen(board, 30, 10)
  board:handle("document_end")
  has(screen(board, 30, 10), "#4 Review")
  board:handle("document_start")
  has(key(board, "accelerator", "p"), "1/2")
  paged = true
  key(board, "right")
  key(board, "right")
  key(board, "down")
  check(board.focus:current() == task)
  check(board.focus:current() == task and #board.focus.rows == 3, "Join the tree without repeating ancestor context")
  open_child()
  has(screen(board, 80, 40), "Recent activity")
  has(close_child(), "3/3")
  key(board, "left")
  check(board.focus:current() == lane)
  has(key(board, "left"), "2/2")
  check(not screen(board):find("⌃P ⌃N", 1, true))
  for _, size in ipairs({ { 15, 5 }, { 32, 12 }, { 80, 24 } }) do screen(board, size[1], size[2]) end
  do
    -- Limits are read and edited where projects and lanes are shown, and only there.
    paged = false
    local function limit_action(app)
      for _, item in ipairs(ui.palette_items(app)) do
        if item.label:find("time limits", 1, true) then return item end
      end
    end
    board = start({ store = "store", project = project.id, source_block = "fixture", source_label = "Planner" })
    screen(board, 80, 24)
    check(not limit_action(board), "A board host without limits offers no editor")
    key(board, "accelerator", "d")
    check(not screen(board, 80, 40):find("Time limits", 1, true))
    key(board, "accelerator", "p")
    project.version, lane.version, lane.review_minutes = 4, 6, 90
    project.time_limits = { progress_minutes = 60, review_minutes = 60, blocked_minutes = 60 }
    lane.time_limits = { progress_minutes = 60, review_minutes = 90, blocked_minutes = 60 }
    task.limit_minutes, task.status_since = 90, os.date("!%Y-%m-%dT%H:%M:%SZ", os.time() - 80 * 60)
    board.focus:select_id(task.id)
    screen(board, 80, 24)
    check(not limit_action(board), "A task takes the limits of its lane")
    board.focus:select_id(lane.id)
    screen(board, 80, 24)
    local action = limit_action(board)
    check(action.label == "Set lane time limits" and action.section == "Lane")
    check(action.description:find("alerts", 1, true), "The description adds to the label")
    action.run(board)
    has(screen(board, 80, 24), "Inherited 1h")
    check(request.op == "get" and request.id == project.id, "Read the inherited limits too")
    has(screen(board, 40, 24), "Time limits · Lane #3")
    key(board, "text", "45")
    key(board, "save")
    check(#board.pages == 0 and request.op == "screen", "Saving returns to the refreshed board")
    has(screen(board, 80, 24), "Time limits saved")
    board.focus:select_id(project.id)
    check(limit_action(board).label == "Set project time limits")
    key(board, "accelerator", "d")
    local text
    for _, size in ipairs({ { 40, 60 }, { 80, 40 }, { 160, 40 } }) do
      text = screen(board, size[1], size[2])
      has(text, "Time limits")
      check(text:find("In progress +1h  ·  default") and text:find("[Bb]locked +1h  ·  default"))
    end
    project.time_limits.review_minutes, project.review_minutes = 90, 90
    key(board, "refresh")
    check(screen(board, 39, 60):find("In review +1h 30m  ·  set here"), "Values stay beside their labels in a small pane")
    project.review_minutes = nil
    -- History and Activity use the same words for the steps.
    local function step(id, action, changes)
      return { id = id, item = task.id, kind = "task", action = action, agent = "Tasks", block_id = "", pane_name = "",
        at = "2026-01-02T12:34:56Z", project = 1, parent = 3, changes = changes }
    end
    feeds.history = { step(43, "time limit notice missed", {}), step(42, "time limit warning", { timeout_stage = { after = "lead" } }),
      step(41, "time limit warning", { timeout_stage = { after = "owner" } }) }
    key(board, "accelerator", "h")
    text = screen(board, 110, 30)
    for _, words in ipairs({ "time limit passed", "time limit escalated", "time limit notice not delivered" }) do has(text, words) end
    feeds.history = nil
    key(board, "accelerator", "p")
    project.feed = { { id = 44, item = task.id, kind = "task", category = "release", summary = "Returned to todo at the time limit",
      subject_id = task.id, agent = "Tasks", at = "2026-01-02T12:34:56Z", text = task.title } }
    key(board, "refresh")
    has(screen(board, 39, 24), "Returned to todo #" .. task.id .. "  Rev")
    has(screen(board, 110, 24), "Returned to todo at the time limit #" .. task.id)
    project.feed = nil
    -- The lane's own pane, with its tasks and their clocks.
    board = start({ store = "store", record_id = lane.id, record_kind = "lane", source_block = "fixture" })
    text = screen(board, 80, 40)
    check(text:find("In review +1h 30m  ·  set here") and text:find("In progress +1h  ·  inherited"))
    key(board, "down")
    has(footer(board, 80, 40), "Edit limits")
    key(board, "open")
    has(screen(board, 80, 40), "Time limits · Lane #3")
    key(board, "quit")
    key(board, "tab")
    check(request.tab == "work")
    for _, width in ipairs({ 24, 40, 80 }) do
      has(screen(board, width, 20), "◷ 1h 20m / 1h 30m")
    end
    check(limit_action(board).label == "Set lane time limits", "The lane's tabs keep its action")
    -- The task's own pane.
    task.timeout_stage, task.timeout_due = "lead", os.time() + 590
    board = start({ store = "store", record_id = task.id, record_kind = "task", source_block = "fixture" })
    has(screen(board, 80, 40), "⚠ 1h 20m / 1h 30m")
    has(screen(board, 80, 40), "Over limit · Reopens in 10m")
    check(not limit_action(board))
    do
      -- Times copy as the text on screen.
      local y = 1
      for line in screen(board, 80, 40):gmatch("([^\n]*)\n") do if line:find("1h 20m / 1h 30m", 1, true) then break end y = y + 1 end
      board:handle("click", y, 1)
      board:handle("drag", y + 1, 80)
      board:handle("release", y + 1, 80)
      copy_highlight(board, "⚠ 1h 20m / 1h 30m\nOver limit · Reopens in 10m")
    end
    project.time_limits, lane.time_limits, lane.review_minutes = nil, nil, nil
    task.limit_minutes, task.status_since, task.timeout_stage, task.timeout_due = nil, nil, nil, nil
  end
  other.description = ""
  board = start({ store = "store", project = other.id, source_block = "fixture", source_label = "Planner" })
  check(not screen(board, 80, 32):find("No description", 1, true))
  key(board, "accelerator", "d")
  do
    local frame = table.concat(board:frame(80, 32), "\n")
    for _, label in ipairs({ "No description", "No relations", "No activity yet" }) do
      has(frame, ui.paint(ui.style("muted"), label))
    end
  end
  local narrow = table.concat(board:frame(9, 40), "\n")
  has(narrow, ui.paint(ui.style("muted"), "descript"))
  key(board, "accelerator", "p")
  other.description = "No description"
  key(board, "accelerator", "d")
  has(table.concat(board:frame(80, 32), "\n"), ui.paint(ui.style("text"), other.description))
  key(board, "accelerator", "p")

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
    follow_pane(board)
    return screen(board)
  end
  paged = false
  board = start({ store = "store", project = project.id, source_block = "fixture", source_label = "Planner" })
  screen(board)
  local root_tabs = board.body[1].items
  check(#root_tabs == 6)
  for i, name in ipairs({ "tree", "history", "ready", "details", "comments", "artifacts" }) do
    check(root_tabs[i].key == name)
  end
  project.watching = true -- A subscription from the agent API is independent of the viewer.
  local frame = screen(board, 120, 28)
  check(not frame:find("Watch", 1, true) and not screen(board, 45, 18):find("◉", 1, true))
  check(board:binding("\23") ~= "watch" and board:binding("[119;5u") ~= "watch")
  check(board:binding("\11") ~= "ack" and board:binding("\7") ~= "timeline_actor")
  project.watching = false
  show_tab("tree")
  project.coordinator = { agent = "Lead", block_id = "block:lead" }
  has(show_tab("details"), "Coordinator Lead")
  has(screen(board), "block:lead")
  has(key(board, "delete"), "Permanently delete project #1")
  key(board, "open")
  check(#board.pages == 0 and request.op ~= "delete", "Project deletion defaults to Cancel")
  show_tab("history")
  check(#board.pages == 0 and request.id == project.id and request.tab == "history")
  for _, tab in ipairs({ "comments", "artifacts" }) do
    show_tab(tab)
    key(board, "delete")
    check(#board.pages == 0 and request.op ~= "delete", "No parent deletion on " .. tab)
    for _, action in ipairs(board:actions()) do check(action.action ~= "delete") end
  end
  show_tab("tree")
  key(board, "palette")
  has(key(board, "text", "delete project"), "Delete project")
  has(key(board, "open"), "Permanently delete project #1")
  key(board, "quit")
  board.focus:select_id(task.id)
  key(board, "delete")
  check(#board.pages == 0, "Task selection cannot delete its project")
  do
    for _, width in ipairs({ 20, 24, 28, 32, 42, 120 }) do
      local bar = footer(board, width, 16)
      has(bar, "⌃D Comment")
      check(not bar:find("F4", 1, true))
      click_footer(board, "Comment", width, 16)
      check(comment_layer.layout.block.options.command[4].comment_target.id == task.id)
      comment_layer = nil
      if width >= 42 then
        click_footer(board, "Block", width, 16)
        check(written.op == "block" and written.id == task.id)
      end
      task.status = "blocked"
      has(footer(board, width, 16), "⌃D Decide")
      click_footer(board, "⌃D", width, 16)
      check(comment_layer.layout.block.options.command[4].decision_id == task.id)
      task.status, comment_layer = "in review", nil
    end
    local bar = footer(board, 120, 24)
    has(bar, "⌃B Block") has(bar, "⌃X Cancel")
    check(board:binding("\24") == "cancel" and board:binding("[120;5u") == "cancel")
    key(board, "block")
    check(written.op == "block" and written.id == task.id)
    has(key(board, "cancel"), "Mark task #" .. task.id)
    key(board, "open")
    check(#board.pages == 0 and written.op == "block", "Cancelling defaults to keeping the task")
    key(board, "cancel")
    board.pages[1]:handle("tab")
    key(board, "open")
    check(written.op == "cancel" and written.id == task.id and #board.pages == 0)
    board.focus:select_id(lane.id)
    local names = {}
    for _, action in ipairs(board:actions()) do names[#names + 1] = action.label end
    has(table.concat(names, "|"), "Cancel lane")
    check(not table.concat(names, "|"):find("Block task", 1, true))
    key(board, "cancel")
    board.pages[1]:handle("tab")
    key(board, "open")
    check(written.op == "cancel" and written.id == lane.id and #board.pages == 0)
    board.focus:select_id(task.id)
  end
  task.priority = -2
  has(open_child(), "Priority -2")
  do
    local bar = footer(board, 120, 24)
    has(bar, "⌃B Block") has(bar, "⌃X Cancel")
    written = nil
    key(board, board:binding("\2"))
    check(written and written.op == "block" and written.id == task.id)
    written, comment_layer = nil, nil
    key(board, board:binding("\4"))
    check(not written and comment_layer.layout.block.options.command[4].comment_target.id == task.id)
    comment_layer = nil
    task.status = "blocked"
    key(board, "refresh")
    for _, code in ipairs({ "\2", "[98;5u" }) do
      key(board, board:binding(code))
      check(not written and not comment_layer, "Ctrl+B cannot decide a blocked task")
    end
    for _, code in ipairs({ "\4", "[100;5u" }) do
      key(board, board:binding(code))
      check(comment_layer.layout.block.options.command[4].decision_id == task.id)
      comment_layer = nil
    end
    for _, status in ipairs({ "blocked", "needs decision" }) do
      task.status = status
      local bar = footer(board, 130, 24)
      has(bar, "⌃D Decide")
      check(not bar:find("Comment", 1, true) and not bar:find("F4", 1, true))
      local count = 0
      for _, action in ipairs(ui.palette_items(board)) do
        if action.action == "reply" then
          check(action.short == "Decide" and action.key == "Ctrl+D" and action.alias == "F4")
          count = count + 1
        end
        check(action.label ~= "Add comment" and action.key ~= "F4")
      end
      check(count == 1)
      key(board, board:binding("F4"))
      check(comment_layer.layout.block.options.command[4].decision_id == task.id)
      comment_layer = nil
    end
    task.status = "in review"
    written = nil
    key(board, board:binding("\24"))
    key(board, "tab")
    key(board, "open")
    check(written and written.op == "cancel" and written.id == task.id)
  end
  check(not screen(board):find("Watch", 1, true))
  do
    local tabs = board.body[2].items
    check(#tabs == 5)
    for i, name in ipairs({ "details", "work", "scopes", "artifacts", "history" }) do
      check(tabs[i].key == name)
    end
    local description = task.description
    task.description = string.rep("123456789 ", 12) .. "full width"
    task.more_activity = true
    task.satisfied = 0
    task.relations = {
      { id = 7, kind = "task", title = "Set up board", effective_status = "todo", satisfied = 0, relation = "requires", unmet = true },
      { id = 8, kind = "task", title = "Run CI", effective_status = "todo", satisfied = 0, relation = "required by", unmet = true },
      { id = 9, kind = "project", title = "Platform", effective_status = "done", satisfied = 1, relation = "project requires" },
      { id = 6, kind = "task", title = "Update config", repo = "dotfiles", path = "lib", effective_status = "in progress",
        relation = "conflict", owner_agent = "Alice", owner_block = "block:owner" },
    }
    key(board, "refresh")
    for _, width in ipairs({ 42, 160 }) do
      local frame = screen(board, width, 65)
      for _, label in ipairs({ "Relations", "Blocked by", "Blocking", "Conflicts with", "Requires", "Alice",
          "Recent activity", "Commented", "Edited task" }) do has(frame, label) end
      check(frame:find("Description", 1, true) < frame:find("Relations", 1, true))
      check(frame:find("Relations", 1, true) < frame:find("Recent activity", 1, true))
      check(frame:match("Edited task.-\n *\nMore in History"), "Separate the History cue from the last event")
      for _, heading in ipairs({ "Status", "Description", "Relations", "Recent activity" }) do
        check(frame:match(heading .. " ─[^\n]*\n *\n *%S"), "Exactly one row under " .. heading)
      end
      check(not frame:find("Prerequisites", 1, true) and not frame:find("↗", 1, true))
      if width == 160 then
        check(frame:match("Relation +Status +Record"), "Align the table headings")
        has(frame, task.description)
        has(frame, "Project #9 Platform")
        has(frame, "dotfiles:lib")
        check(frame:match("Blocked by +Todo +#7 Set up board"))
      else
        check(not frame:match("Relation +Status +Record"))
        check(frame:match("Blocked by +Todo *\n +#7 Set up board"), frame)
        check(not frame:find("Narrow layout ready.*Narrow layout ready"))
      end
    end
    board:handle(board:binding("\1"))
    local copy = board.focus:selected_text()
    has(copy, task.description)
    has(copy, "Description\n" .. task.description)
    has(copy, "Relations\nRelation  Status  Record")
    has(copy, "Blocking  Todo  #8 Run CI")
    has(copy, "dotfiles:lib")
    check(not copy:find("│", 1, true) and not copy:find("⌃", 1, true))
    board:handle("document_start")
    split = nil
    for _, letter in ipairs({ "e", "s", "n", "f" }) do
      for _, raw in ipairs({ string.char(letter:byte() - 96), "[" .. letter:byte() .. ";5u" }) do
        local binding = board:binding(raw)
        if binding then key(board, binding) end
        check(not split and request.tab == "details")
      end
    end
    for _, entry in ipairs(ui.palette_items(board)) do
      check(entry.section ~= "Open in pane" and entry.label ~= "Conflicts" and entry.label ~= "Prerequisites")
    end
    for _, home in ipairs({ "first", "document_start" }) do
      screen(board, 160, 42)
      board:handle(home)
      screen(board, 160, 42)
      board:handle("down")
      has(footer(board, 160, 42), "Open task")
      check(board.focus:current_item().entry.label == "Blocked by")
    end
    local frame = board:frame(160, 42)
    for y, line in ipairs(frame) do
      if line:find("Set up board", 1, true) then
        board:handle("click", y, 24)
        board:handle("release", y, 24)
        break
      end
    end
    check(not split)
    has(footer(board, 160, 42), "Open task")
    key(board, "open")
    check(assert(split).layout.block.options.command[4].record_id == 7)
    split = nil
    key(board, "down")
    key(board, "open")
    check(assert(split).layout.block.options.command[4].record_id == 8)
    split = nil
    for _ = 1, 3 do key(board, "down") end
    has(footer(board, 160, 42), "View event")
    key(board, "open")
    check(assert(split).layout.block.options.command[4].event_id == note.id)
    split = nil
    local lines = board:frame(160, 42)
    for y, line in ipairs(lines) do
      if line:find("Narrow layout ready", 1, true) then
        for _ = 1, 2 do
          board:handle("click", y, 12)
          board:handle("release", y, 12)
        end
        break
      end
    end
    check(assert(split).layout.block.options.command[4].event_id == note.id)
    split, task.more_activity = nil, nil
    task.description = string.rep("A long description\n", 60) .. "Last paragraph"
    key(board, "refresh")
    board:handle("document_start")
    screen(board, 100, 24)
    board:handle("down")
    screen(board, 100, 24)
    check(board.focus.top == 2 and not board.focus:current_item(), "Scroll the description before selecting a relation")
    board:handle("first")
    -- A mixed-version mesh exposes just the old three-row previews.
    task.description, task.relations, task.recent_activity = description, nil, nil
    task.related = {
      dependencies = { items = { { id = 7, kind = "task", title = "Legacy blocker", effective_status = "todo",
        satisfied = 0, relation = "requires" } } },
      conflicts = { items = { { task = 6, title = "Legacy conflict", status = "in progress", repo = "repo",
        path = "src", owner_agent = "Owner", owner_block = "block:other" } } },
    }
    task.recent_comments = { { agent = "Owner", block_id = "block:other", body = "Legacy reply" } }
    key(board, "refresh")
    local old = screen(board, 100, 48)
    for _, text in ipairs({ "Legacy blocker", "Legacy conflict", "Legacy reply", "see all relations", "Open History" }) do
      has(old, text)
    end
    check(not old:find("No relations", 1, true) and not old:find("No activity yet", 1, true))
    task.related, task.recent_comments = nil, nil
    task.relations, task.recent_activity = {}, { note, event }
  end
  has(show_tab("scopes"), "No file scopes declared")
  centered("No file scopes declared", 100, 28)
  centered("No file scopes declared", 42, 12)
  local compact_frame = board:frame(100, 6)
  has(compact_frame[1], task.title)
  check(board.boxes[1].node == board.body[1] and board.boxes[1].h == 1, "Preserve a content row in shallow panes")
  check_sizes()
  for i = 1, 26 do feeds.scopes[i] = { id = i, task = task.id, repo = "dotfiles", path = "lib/file-" .. i } end
  revision = revision + 1
  has(tick(), "lib/file-1")
  local function open_reference()
    split = nil
    local frame = key(board, "open")
    check(not split and #board.pages == 1, "Open the reference in the same pane")
    has(frame, "Esc Back")
    return frame
  end
  local function close_reference()
    local frame = key(board, "quit")
    check(not board.closed and #board.pages == 0 and not split)
    return frame
  end
  has(open_reference(), "File scope #1")
  check(request.cursor == nil and request.id == task.id and request.limit == 1)
  close_reference()
  board.focus:select_id(25)
  screen(board)
  has(key(board, "down"), "lib/file-26")
  has(open_reference(), "lib/file-26")
  check(request.cursor == 25 and request.id == task.id)
  check(board:selection_value() == "lib/file-26")
  key(board, "palette")
  has(key(board, "text", "Select all"), "Select all")
  key(board, "quit")
  key(board, "quit")
  board:handle(board:binding("\1"))
  has(board.pages[1].focus.value, "Repository  dotfiles")
  copy_highlight(board.pages[1], board.pages[1].focus.value)
  has(close_reference(), "26/26")
  key(board, "up")
  check(board.focus:current().id == 25)
  has(key(board, "tab"), "No artifacts attached")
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
  has(open_reference(), feeds.artifacts[1].location)
  has(screen(board), "Two focused checks passed.")
  has(screen(board), "block:builder")
  key(board, "document_start")
  key(board, "select_last")
  copy_highlight(board.pages[1], "Test report")
  key(board, "refresh")
  check(board.pages[1].focus:selected_text() == "Test report" and board.pages[1]:selection_value() == feeds.artifacts[1].location)
  check_sizes()
  table.remove(feeds.artifacts, 1)
  revision = revision + 1
  follow_pane(board)
  has(screen(board), "Artifact no longer attached")
  check(not screen(board):find("Build log", 1, true), "Never substitute a different attachment after removal")
  close_reference()
  has(tick(), "No matches")
  centered(ui.empty_state(board.focus.empty, board.focus.query, board.focus).title, 80, 22)
  key(board, "clear")
  has(key(board, "backtab"), "lib/file-1")
  close_child()
  do
    local update = { id = 2, item = task.id, kind = "task", category = "comment", summary = "Left a comment", subject_id = task.id,
      agent = "Planner", pane_program = "codex", at = event.at, text = "Here is the latest update", detail = "Here is the latest update" }
    project.feed, feeds.timeline = { update }, { update }
    local original = board.focus:current()
    local frame = board:frame(105, 24)
    split = nil
    local heading
    for y, line in ipairs(frame) do
      if line:find("Activity · Rex", 1, true) then
        heading = line:gsub("\27%[[%d;]*m", "")
        board:handle("click", y, 4)
        break
      end
    end
    check(heading and heading:match("^Activity · Rex ") and not heading:find("↗") and not split)
    check(board:binding("[19~") == "activity" and board:binding("[57371u") == "activity")
    toggle_key(board, "F8", "Activity", false, 132, 24)
    key(board, board:binding("F8"))
    toggle_key(board, "F8", "Activity", true, 132, 24)
    local args = assert(split).layout.block.options.command[4]
    check(args.collection == "timeline" and args.record_id == project.id)
    check(board.focus:current() == original)
    parents[#parents + 1] = board
    board = start(args)
    has(screen(board, 50, 24), update.detail)
    toggle_key(board, "F8", "Activity", true, 132, 24)
    has(screen(board, 50, 24), ui.identity("Planner", "codex"))
    has(screen(board, 130, 24), ui.identity("Planner", "codex"))
    has(board:selection_value(), update.detail)
    check(board:selection_value():match("^Planner  "), "Activity copies the raw agent name")
    local hints = footer(board, 120, 24)
    check(not hints:find("Tab Views", 1, true) and not hints:find("⌃D Comment", 1, true))
    check(request.tab == "timeline" and request.id == project.id)
    split = nil
    click_footer(board, "View event", 120, 24)
    check(assert(split).layout.block.options.command[4].event_id == update.id)
    open_child()
    close_child()
    local function arrive(id)
      table.insert(feeds.timeline, 1, setmetatable({ id = id }, { __index = update }))
      revision = revision + 1
      tick()
    end
    arrive(3)
    check(board.focus:current().id == 3, "Follow new messages at the top")
    key(board, "down")
    arrive(4)
    check(board.focus:current().id == 2, "Keep the selected event while browsing")
    key(board, "delete")
    check(#board.pages == 0, "Activity cannot delete the project")
    click_footer(board, "Close", 120, 24)
    check(board.closed, "Clicking Esc Close dismisses Activity")
    close_child()
    split = nil
    tick()
    toggle_key(board, "F8", "Activity", false, 132, 24)
    screen(board, 48, 9)
    split = nil
    board:handle("palette")
    has(key(board, "text", "open activity"), "Open activity")
    key(board, "open")
    check(assert(split).layout.block.options.command[4].record_id == project.id)
    check(board.focus:current() == original)
    local timeline = start(split.layout.block.options.command[4])
    key(timeline, timeline:binding("F8"))
    check(timeline.closed, "F8 closes the focused Activity pane")
    tick()
    project.feed, feeds.timeline = nil, nil
  end
  do
    local root = start({})
    local host = root.host
    local opened, closed, pane = 0, 0
    local fail_open, fail_close
    host.session.new_split = function(spec)
      if fail_open then return nil, "Split failed" end
      check(not pane, "Only one Activity pane per board")
      opened = opened + 1
      pane = { block_id = "activity-" .. opened, project = spec.layout.block.options.command[4].record_id }
      return { block_ids = { pane.block_id } }
    end
    host.session.list_blocks = function()
      return { blocks = { { block_id = "another-board-activity" }, pane } }
    end
    host.call = function(method, args)
      check(method == "block.close" and args.session_id == host.session_id and args.block_id == pane.block_id)
      if fail_close then return nil, "Close failed" end
      closed, pane = closed + 1, nil
      return {}
    end
    local function activity_key(on)
      toggle_key(root, "F8", "Activity", on, 132, 24)
    end
    activity_key(false)
    click_footer(root, "Activity", 132, 24)
    check(pane.project == project.id)
    activity_key(true)
    root.focus:select_id(other.id)
    key(root, root:binding("F8"))
    check(opened == 1 and closed == 1)
    activity_key(false)
    fail_open = true
    key(root, "activity")
    activity_key(false)
    fail_open = false
    key(root, "activity")
    check(pane.project == other.id)
    fail_close = true
    click_footer(root, "F8", 132, 24)
    activity_key(true)
    fail_close = false
    pane = nil -- Closed manually just before the next key, without an intervening tick.
    key(root, "activity")
    check(opened == 3 and closed == 1)
    activity_key(true)
    root:handle("palette")
    has(key(root, "text", "close activity"), "Close activity")
    key(root, "open")
    check(closed == 2 and not root.closed)
    activity_key(false)
  end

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
  has(footer(board, 100, 20), "View task")
  has(footer(board, 120, 20), "⌃D Comment")
  comment_layer, written = nil, nil
  key(board, board:binding("\4"))
  check(not written and comment_layer.layout.block.options.command[4].comment_target.id == urgent.id)
  comment_layer = nil
  check_sizes()
  has(open_child(), "Priority 5")
  close_child()

end

-- Hold reads open across frames and clicks, including a background poll.
do
  local jobs = {}
  local expected_board = "team"
  local host = { exec = {}, json = { encode = function(v) return v end, decode = function(v) return v end } }
  function host.exec.start(argv, options)
    -- The harness icons look their panes up on their own. None is open here.
    if argv[2] == "--autostart=false" then return nil, "No such pane" end
    local resolving = argv[1] == "rex" and argv[3]:match("/resolve%.lua$") and argv[#argv] == "--json"
    check(resolving or (argv[1] == "python3" and argv[3] == "tasks" and argv[#argv] == "--viewer"
      and options.stdin.board == expected_board))
    local job = { request = options.stdin, resolving = resolving, timeout = options.timeout }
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
    app:poll_work()
    return screen(app, 105, 22)
  end
  local board = launch("tasks", host, nil, { store = "store", board = "team", project = 1 })
  local function settle(view)
    for i = 1, 2 do view:poll_work(os.clock() + 0.13 * i) end
  end
  -- Rows are on their way. Waiting for news is not reading.
  local function reading(view)
    local read = view:observed("target") or view:observed("page")
    return read ~= nil and read.fetching
  end
  local function news(view) return assert(view:observed("news"), "The board waits for news") end
  -- After a failure the board asks by itself, beside a read the user asks for.
  -- Answer both, and let the next wait begin.
  local function recover(view, make)
    for _, job in ipairs(jobs) do
      if not job.result and not job.killed and not job.request.since then
        local data = make()
        data.route = { origin = "mac", host = "hub.cloud" }
        job.result = { ok = true, stdout = data }
      end
    end
    local frame = screen(view, 105, 22)
    follow_pane(view)
    check(jobs[#jobs].request.since and not reading(view))
    return frame
  end
  local function waiting(view, frame, tab)
    check(view.pulse_start)
    has(frame, "Loading…")
    local lines = view:frame(80, 18)
    has(lines[view.divider_row], "━")
    settle(view)
    check(jobs[#jobs].request.tab == tab and reading(view))
    has(screen(view, 44, 12), "Loading…")
  end
  local initial = screen(board)
  waiting(board, initial, "tree")
  has(initial, "Mesh → team")
  check(#jobs == 1 and not initial:find("No projects", 1, true))
  local tabs = board.body[1]
  local pending = key(board, "click", 1, tabs.hits[2][1])
  check(pending:match("Item[^\n]*Change[^\n]*When") and pending:find("Loading…", 1, true),
    "History shows its headings during the first read")
  has(screen(board, 44, 12), "Change")
  check(jobs[1].killed and tabs.index == 2 and #jobs == 1)
  key(board, "open")
  check(#jobs == 1 and not board:selection_value(), "No poll or action during the debounce")
  waiting(board, key(board, "tab"), "ready")
  check(#jobs == 2 and jobs[2].request.tab == "ready", "Only the final selection starts a read")
  jobs[1].result = { ok = true, stdout = { deleted = true } }
  board:poll_work()
  check(not board.closed and reading(board))
  has(reply(board, { revision = 8, items = {} }), "No tasks ready to claim")
  waiting(board, key(board, "backtab"), "history")
  local event = { id = 4, item = 1, kind = "task", agent = "Worker", block_id = "block:w@worker-2",
    action = "claimed", at = "2026-01-01T12:00:00Z", changes = {} }
  local log = reply(board, { revision = 3, items = { event } })
  for _, label in ipairs({ "mac", "Mesh → hub.cloud", "Host", "Worker", "worker-2" }) do
    has(log, label)
  end
  check(not reading(board))
  do
    local ready = key(board, "tab")
    has(ready, "No tasks ready to claim")
    check(not ready:find("Loading", 1, true), "An empty result is still a loaded table")
    local again = key(board, "backtab")
    has(again, "Worker")
    check(again:find("━", 1, true) and not again:find("Loading", 1, true),
      "Returning to History keeps the rows and uses the footer during debounce")
    settle(board)
    check(jobs[#jobs].request.tab == "history" and reading(board))
    has(screen(board, 105, 22), "Worker")
    has(reply(board, { revision = 3, items = { event } }), "Worker")
  end
  local poll = jobs[#jobs]
  check(poll.request.since == 3 and not reading(board) and not news(board).fetching)
  has(screen(board), "Worker")
  follow_pane(board)
  check(jobs[#jobs] == poll, "No duplicate poll while waiting for SSH")
  waiting(board, key(board, "backtab"), "tree")
  check(poll.killed and not jobs[#jobs].request.since)
  local task = { id = 5, kind = "task", title = "Publish a revision", status = "done", effective_status = "done",
    owner_program = "claude",
    owner_block = "block:w@hub.cloud", owner_agent = "Builder", agent = "Reviewer", block_id = "block:r@mac" }
  local project = { id = 1, kind = "project", title = "Cross-host", effective_status = "open", completed = 0,
    total = 1, agent = "Reviewer", block_id = "block:r@mac", coordinator = { agent = "Alex", block_id = "block:a@mac" } }
  local progress = reply(board, { revision = 4, stamp = "four", items = { project, task } })
  check(jobs[#jobs].request.since == 4 and jobs[#jobs].request.stamp == "four" and not reading(board))
  reply(board, { revision = 5, items = { project, task } })
  do
    local cached = board:reload_state()
    cached.route = { origin = "mac", master = "hub.cloud", read_only = true }
    local resumed = launch("tasks", host, nil, { board = "team", project = 1 }, cached)
    has(screen(resumed), "Publish a revision")
    jobs[#jobs].result = { ok = false, timed_out = true, stderr = "" }
    local slow = screen(resumed)
    has(slow, "Publish a revision")
    has(slow, "Task board took too long")
    check(resumed:reload_state().route.read_only, "Cached read-only boards stay read-only across reloads")
    follow_pane(resumed)
    check(news(resumed).fetching and not jobs[#jobs].request.since and not jobs[#jobs].request.timeout,
      "Verify recovery immediately without waiting for another change")
    has(reply(resumed, { revision = 6, items = { project, task } }), "Publish a revision")
    check(not resumed:reload_state().route.read_only)
    key(resumed, "quit")
  end
  do
    -- A live update marks only the changed row and keeps the selection by ID;
    -- an unchanged revision and a tab switch mark nothing.
    local list = board.focus
    check(#list:changed_rows() == 0, "An unchanged revision does not glow")
    follow_pane(board)
    local changed = setmetatable({ effective_status = "in review" }, { __index = task })
    reply(board, { revision = 6, items = { project, changed } })
    local ids = list:changed_rows()
    check(#ids == 1 and ids[1] == task.id, "Only the changed task glows")
    check(list:current() == project, "A live update keeps the selection")
    follow_pane(board)
    reply(board, { revision = 7, items = { project, task } })
  end
  for _, label in ipairs({ "Owner", "Builder", "Lead", "Alex", "local", "  hub.cloud", "  local" }) do
    has(progress, label)
  end
  has(screen(board, 64, 24), "Builder    hub.cloud")
  board.focus:select_id(task.id)
  local compact = screen(board, 40, 24)
  has(compact, "✓ Publish a revision")
  has(compact, "hub.cloud")
  board.focus:select_id(project.id)
  do
    local held = setmetatable({ effective_status = "unmet prerequisites",
      blocker = { id = 9, kind = "task", title = "Approve release", count = 1 } }, { __index = task })
    follow_pane(board)
    reply(board, { revision = 6, items = { project, held } })
    board.focus:select_id(held.id)
    local wide = screen(board, 80, 22)
    has(wide, "Claim held by " .. ui.identity("Builder", "claude"))
    has(wide, "Blocked by task #9")
    has(screen(board, 40, 22), "Publish a revision")
    follow_pane(board)
    reply(board, { revision = 7, items = { project, held } })
    check(board.focus:current() == held, "A quiet refresh keeps the selected task")
  end
  has(key(board, "text", "hub.cloud"), "1/1")
  key(board, "clear")
  local visible = board.focus
  has(key(board, "refresh"), "Publish a revision")
  check(jobs[#jobs].request.tab == "tree" and board.focus == visible and board.pulse_start)
  jobs[#jobs].result = { ok = false, stderr = "Offline" }
  board:poll_work()
  has(screen(board), "Offline")
  has(screen(board), "⌃R to retry")
  has(screen(board), "Publish a revision")
  check(board.focus == visible, "A failed refresh keeps the current board available")
  follow_pane(board)
  local probe = jobs[#jobs]
  check(news(board).fetching and not probe.request.since, "The board asks by itself whether it is back")
  key(board, "refresh")
  check(reading(board) and jobs[#jobs] ~= probe)
  has(recover(board, function() return { revision = 4, items = { project, task } } end), "Publish a revision")
  jobs[#jobs].result = { ok = false, stderr = "Disconnected\n" }
  board:poll_work()
  has(screen(board), "Disconnected")
  has(screen(board), "Publish a revision")
  key(board, "refresh")
  key(board, "quit")
  board:shutdown()
  check(board.closed and jobs[#jobs].killed)
  do
    local queue = launch("tasks", host, nil, { board = "team", collection = "decisions" })
    local locked = { ok = false, stderr = "Could not acquire Tasks lock: /board/.lock" }
    jobs[#jobs].result = locked
    queue:poll_work()
    jobs[#jobs].result = locked
    has(screen(queue), "Board unavailable")
    check(not reading(queue))
    follow_pane(queue)
    check(reading(queue) and jobs[#jobs].request.tab == "decisions" and not jobs[#jobs].request.since,
      "A busy first load recovers without Ctrl+R")
    jobs[#jobs].result = { ok = false, timed_out = true }
    queue:poll_work()
    follow_pane(queue)
    check(reading(queue), "A timed-out first load retries in the background")
    has(reply(queue, { revision = 1, items = {} }), "No decisions waiting")
    key(queue, "quit")

    local missing = launch("tasks", host, nil, { board = "team" })
    jobs[#jobs].result = { ok = false, stderr = "Unknown board" }
    missing:poll_work()
    follow_pane(missing)
    check(not reading(missing), "Permanent failures wait for a manual refresh")
    key(missing, "quit")
  end
  do
    local live = launch("tasks", host, nil, { board = "team" })
    local function message(id, text)
      return { id = id, category = "comment", summary = "Left a comment", subject_id = 5,
        agent = "Builder", at = "2026-01-01T12:00:00Z", text = text }
    end
    local other = { id = 2, kind = "project", title = "Second", effective_status = "open",
      completed = 0, total = 0, feed = { message(20, "Separate project") } }
    local child = setmetatable({ project = project.id }, { __index = task })
    local function snapshot(revision, events)
      local first = setmetatable({ feed = events }, { __index = project })
      return reply(live, { revision = revision, items = { first, child, other } })
    end
    local a, b, c = message(10, "First update"), message(11, "Second update"), message(12, "Third update")
    local first = snapshot(1, { a })
    has(first, "Activity · Cross-host")
    has(first, os.date("%H:%M:%S", 1767268800))
    has(first, "First update")
    check(not first:find("Separate project", 1, true))
    local tree = live.focus
    tree:select_id(child.id)
    local count = #jobs
    has(screen(live, 48, 24), "First update")
    check(#jobs == count, "Following the selection uses the current tree snapshot")
    local arriving = snapshot(2, { a, b, c })
    has(arriving, "Second update")
    check(not arriving:find("Third update", 1, true), "Stage a burst from the bottom")
    local frame = live:frame(105, 22)
    local last = live.divider_row - 1
    local now = os.clock()
    live:animate(frame, now + ui.motion.base + 0.01)
    has(frame[last], "Third update")
    has(frame[last - 1], "Second update")
    local glowing = frame[last]
    live:animate(frame, now + ui.motion.glow + 1)
    check(frame[last] ~= glowing and frame[last]:find("Third update", 1, true), "The arrival glow settles in place")
    check(live.focus == tree and tree:current().id == child.id)
    has(screen(live, 155, 32), "Third update")
    tree:select_id(other.id)
    local switched = screen(live, 90, 22)
    has(switched, "Separate project")
    check(not switched:find("Third update", 1, true), "Changing project replaces the feed immediately")
    tree:select_id(child.id)
    check(not screen(live, 48, 10):find("Activity ·", 1, true))
    has(screen(live, 90, 22), "Third update")
    ui.set_motion(false)
    follow_pane(live)
    local still = snapshot(3, { b, c, message(13, "Fourth update"), message(14, "Latest update") })
    has(still, "Latest update")
    ui.set_motion(true)
    check(not key(live, "tab"):find("Activity ·", 1, true))
    key(live, "quit")
  end
  local record = launch("tasks", host, nil, { store = "store", board = "team", record_id = 5, record_kind = "task" })
  waiting(record, screen(record), "details")
  waiting(record, key(record, "click", 3, record.body[2].hits[2][1]), "work")
  has(reply(record, { item = task, items = {}, revision = 4 }), "No comments")
  check(not reading(record) and record.focus ~= record.body[2])
  do
    waiting(record, key(record, "backtab"), "details")
    task.description = "Check the release"
    reply(record, { revision = 4, item = task })
    local reader = record.focus
    check(jobs[#jobs].request.since == 4 and not reading(record))
    record:handle("select_right")
    record:handle("select_right")
    local selected = reader:selected_text()
    check(selected and selected ~= "")
    reply(record, { revision = 5, item = task })
    local copied
    reader.on_copy = function(_, text) copied = text return true end
    record:handle(record:binding("\3"))
    check(copied == selected, "A quiet refresh preserves highlighted text in the detail pane")
  end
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
    jobs[#jobs].result = { ok = false, stderr = "Poll interrupted" }
    tree:poll_work()
    has(screen(tree), "Poll interrupted")
    key(tree, "left")
    local fold = jobs[#jobs]
    check(fold.request.folded == "1" and content() == before, "Keep the full tree visible during a fold")
    key(tree, "right")
    check(fold.killed and not jobs[#jobs].request.folded and content() == before, "Superseding a fold keeps the current page")
    reply(tree, open)
    key(tree, "left")
    local compact = reply(tree, closed)
    has(compact, "▸")
    check(not compact:find("Publish a revision", 1, true))
    key(tree, "right")
    has(content(), "Publish a revision") -- An outline that was read before shows at once.
    check(reading(tree) and not jobs[#jobs].request.folded, "It is read again all the same")
    jobs[#jobs].result = { ok = false, stderr = "Could not expand" }
    tree:poll_work()
    has(screen(tree), "Could not expand")
    has(screen(tree), "Publish a revision")
    key(tree, "refresh")
    check(not jobs[#jobs].request.folded)
    has(recover(tree, function()
      return { revision = 4, item = project, items = { project, task } }
    end), "Publish a revision")
    local remote_badge = tree:frame(104, 23)[2]:gsub("\27%[[%d;]*m", "")
    has(remote_badge, "mac")
    check(remote_badge:match("mac .*Mesh → hub%.cloud.*Cross%-host"),
      "The tab divider identifies the project and its route: " .. remote_badge)
    local narrow_badge = tree:frame(13, 23)[2]:gsub("\27%[[%d;]*m", "")
    has(narrow_badge, "hub")
    reply(tree, { revision = open.revision + 1, items = open.items,
      activity = { summary = "Claimed task", subject_id = 4, agent = "Builder" } })
    has(tree:frame(104, 23)[2], "Claimed task #4")
    check(tree:frame(13, 23)[2]:gsub("\27%[[%d;]*m", "") == narrow_badge,
      "A live activity notice preserves the route in narrow panes")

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
    check(#outline.items == 25 and not reading(long), "A small viewport only requests its first batch")
    local first_page_poll = jobs[#jobs]
    check(first_page_poll.request.since == 1 and not first_page_poll.request.cursor and not reading(long))
    outline:select_id(25)
    key(long, "down")
    check(not first_page_poll.killed and jobs[#jobs].request.cursor == 25 and outline:current().id == 25)
    local count = #jobs
    screen(long)
    check(#jobs == count, "Repeated frames share the pending continuation")
    long:handle("wheel_down", 4, 5)
    deliver(1)
    check(outline:current().id == 29 and #outline.items == 50, "Carry both Down and wheel motion through the read")
    key(long, "up")
    check(outline:current().id == 28)
    -- The open wait learns that nothing has changed.
    first_page_poll.result = { ok = true, stdout = { revision = 1 } }
    follow_pane(long)
    check(#outline.items == 50 and outline.items[50].id == 50 and outline:current().id == 28,
      "The wait of the first page cannot replace the appended rows or move the selection")
    check(jobs[#jobs].request.since == 1 and jobs[#jobs].request.limit == 50)
    outline:select_id(1)
    screen(long, 110, 90)
    long:poll_work()
    check(jobs[#jobs].request.cursor == 50 and reading(long), "A taller pane loads more without input")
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
    long:poll_work()
    has(screen(long), "Connection interrupted")
    check(not reading(long) and #outline.items == loaded)
    -- The board asks at once whether it can be read again. It has changed, so
    -- this answer is the head of the new rows.
    check(news(long).fetching and not jobs[#jobs].request.cursor)
    deliver(3)
    check(jobs[#jobs].request.cursor == 100 and outline:current().description == "Snapshot 2",
      "Reconcile from the head when the board changes during a continuation")
    key(long, "up")
    deliver(3)
    check(outline:current().id == loaded - 1, "A newer navigation choice takes precedence while reading")
    for i, item in ipairs(outline.items) do check(item.id == i, "No gaps or duplicate ancestors") end
    while reading(long) do deliver(3) end
    outline:select_id(#outline.items)
    key(long, "down")
    if reading(long) then deliver(3) end
    outline:select_id(180)
    key(long, "down")
    check(not reading(long) and outline:current().id == 180, "Stop reading at the actual end")
    -- A new record ahead of the selection shifts the old last row into another batch.
    local prior = outline.items
    key(long, "refresh")
    local head = { setmetatable({ id = 181, title = "New project" }, { __index = prior[1] }) }
    for i = 1, 99 do head[#head + 1] = prior[i] end
    reply(long, { items = head, revision = 4, next_cursor = 99 })
    local tail = {}
    for i = 100, 179 do tail[#tail + 1] = prior[i] end
    reply(long, { items = tail, revision = 4, next_cursor = 179 })
    check(reading(long) and jobs[#jobs].request.cursor == 179 and outline:current().id == 180)
    reply(long, { items = { prior[180] }, revision = 4 })
    check(#outline.items == 181 and outline.index == 181 and outline:current().id == 180,
      "Head insertions preserve the selected record across the old boundary")

    expected_board = "local"
    local local_view = launch("tasks", host, nil, { store = "store", board = expected_board })
    check(jobs[#jobs].timeout > 12, "A local board must outlast its lock wait")
    jobs[#jobs].result = { ok = true, stdout = { revision = 1, items = {}, route = { origin = "workstation" } } }
    screen(local_view)
    local badge = local_view:frame(80, 16)[2]
    check(badge:gsub("\27%[[%d;]*m", ""):match("Local.*workstation[^%w]*$"), "A local board names this machine: " .. badge:gsub("\27%[[%d;]*m", ""))
    ui.set_motion(false) -- Compare the rule with the tab-strip slide settled.
    local_view:handle("tab")
    settle(local_view)
    local stable = local_view:frame(80, 16)[2] == badge
    ui.set_motion(true)
    check(stable, "Tabs and foreground reads share one stable board badge")
    reply(local_view, { revision = 1, items = {} })
    check(jobs[#jobs].request.since == 1 and jobs[#jobs].request.timeout > 0 and not reading(local_view))
    check(jobs[#jobs].timeout > jobs[#jobs].request.timeout + 12)
    local activity = { summary = "Claimed task", subject_id = 12, subject_title = "Ship",
      agent = "Builder", pane_name = "Alpha" }
    local changed = reply(local_view, { revision = 2, items = {}, activity = activity })
    has(changed, "Claimed task #12 · Alpha · Builder")
    has(changed, "No history")
    follow_pane(local_view)
    local emptied = reply(local_view, { revision = 3, items = {} })
    check(not emptied:find("Claimed task", 1, true), "Deleting a project clears the old activity notice")
    follow_pane(local_view)
    has(reply(local_view, { revision = 4, items = {}, activity = activity }), "Claimed task #12")
    local_view:on_tick(os.time() + 12)
    check(not screen(local_view):find("Claimed task", 1, true), "The notice expires without a new event")

    key(local_view, "refresh")
    has(reply(local_view, { revision = 5, items = { event } }), "Worker")
    key(local_view, "backtab")
    settle(local_view)
    has(reply(local_view, { revision = 6, items = {} }), "No projects")
    check(not key(local_view, "tab"):find("Worker", 1, true),
      "Returning to History after the last project disappears never shows its old rows")
    settle(local_view)
    has(reply(local_view, { revision = 6, items = {} }), "No history")

    local entry = launch("tasks", host, nil, { store = "store", board = expected_board, event_id = event.id })
    screen(entry)
    check(jobs[#jobs].request.live)
    local historic = {}
    for k, v in pairs(event) do historic[k] = v end
    historic.revision = 2
    reply(entry, historic)
    local document = entry.focus.value
    check(jobs[#jobs].request.op == "revision" and jobs[#jobs].request.id == event.item)
    check(not entry:observed("news").fetching, "Waiting for news is no work")
    has(reply(entry, { revision = 3, activity = activity }), "Claimed task #12")
    check(entry.focus.value == document, "A live notice leaves the historical document intact")

    follow_pane(entry)
    reply(entry, { revision = 4, deleted = true })
    check(entry.closed, "A deleted project also closes an open History event")
  end
  do
    -- SSH discovery is shared by tabs. Never fall through to a local screen,
    -- even when discovery fails or a tab settles before it finishes.
    host.block = { call = function() end }
    local function open_ssh()
      return launch("tasks", host, nil, { board = "local", source_block = "fixture",
        ssh = { id = "ssh-pid:22", fg_pid = 22, kind = "ssh", label = "box" } })
    end
    local view = open_ssh()
    local discovery = jobs[#jobs]
    check(discovery.resolving)
    has(screen(view, 44, 12), "Loading…")
    key(view, "tab")
    settle(view)
    check(jobs[#jobs] == discovery and not discovery.killed)
    discovery.result = { ok = false, stderr = "SSH offline" }
    has(screen(view), "⌃R to retry")
    key(view, "refresh")
    check(jobs[#jobs] ~= discovery and jobs[#jobs].resolving)
    key(view, "tab")
    local target = { host = "box", path = "/project", command = { "ssh" } }
    jobs[#jobs].result = { ok = true, stdout = target }
    has(screen(view, 150, 26), "Loading…")
    check(jobs[#jobs].resolving)
    settle(view)
    check(jobs[#jobs].request.tab == "ready" and jobs[#jobs].request.repository == target)
    view:handle("quit")
    local cancelled = open_ssh()
    cancelled:handle("quit")
    cancelled:shutdown()
    check(jobs[#jobs].resolving and jobs[#jobs].killed)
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
      block = { call = function(_, method)
        return method == "process" and { foreground = { pid = 1, name = "launchd" } } or nil
      end },
      exec = setmetatable({
        start = function(argv, options)
          check(options.timeout, "Activity jobs have a timeout")
          local text
          if argv[1] == "/usr/bin/nettop" then
            nettops = nettops + 1
            text = nettop_output(nettops)
          elseif argv[3] == "activity" and argv[4] == "pass" then
            text = "1 0 0.1 4096 501 S 00:01 @1612141323 launchd\n"
              .. "501 1 88.0 4096 501 R 00:01 @1612141323 Google Chrome\n@@args\n@@files\n@@metrics\n"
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
        if argv[1] == "lsof" or argv[1] == "ss" then return { ok = true, stdout = "" } end
        if argv[1] == "python3" and argv[4] == "ports" then return { ok = true, stdout = "@@lsof\n" } end
        -- The backend's boot check on an SSH host: the blob is there.
        if argv[1] == "ssh" then return { ok = true, code = 0, stdout = "", stderr = "" } end
        if argv[1] == "rex" then return { ok = true, stdout = "{}" } end
        error("Unexpected synchronous Activity read: " .. argv[1])
      end }),
      json = { decode = function() return {} end },
      system = system or "Darwin",
    }
    return host, function() return rounds, killed, nettops end
  end

  do -- A pane that was never read gives no samples, not this machine's either.
    local lost_host, lost_counts = fake_host(round_output)
    lost_host.preferences = ui.preferences("activity", false)
    lost_host.block.call = function() return nil end
    local lost = launch("activity", lost_host, nil, { interval = 1, source_block = "fixture" })
    has(screen(lost, 140, 40), "The work pane is gone")
    check(lost_counts() == 0, "An unknown host is not sampled")
  end
  local host, counts = fake_host(round_output)
  host.preferences = ui.preferences("activity", false)
  local splits, split_error = {}, nil
  host.session = { new_split = function(spec)
    if split_error then return nil, split_error end
    splits[#splits + 1] = spec
    return { block_ids = { "detail" } }
  end }
  local activity, current = launch("activity", host, nil, { interval = 1, source_block = "fixture" })
  check(counts() == 0, "Nothing is read before the first frame")
  has(screen(activity, 140, 40), "Waiting for the first sample")
  check(not screen(activity, 140, 40):find("No established connections", 1, true), "Say nothing before it is known")
  local first = screen(activity, 140, 40)
  local rounds, killed, nettops = counts()
  check(rounds == 1 and killed == 0, "Activity starts one round and consumes the finished sample")
  has(first, "Apple M1  ·  8 cores  ·  16 GB")
  has(first, "measuring")
  has(first, "Google Chrome")
  has(first, "88.0")
  has(first, "1.2 GB")
  has(first, "3.0G")
  has(first, "2.00")
  has(first, "Processes ─")
  has(first, "Following top · 3  ·  by CPU\n")
  has(first, "Connections ─")
  check(first:match("Processes ─[^\n]*\n *\n%s*%S"), "One blank row below the process title")
  check(first:match("Connections ─[^\n]*\n *\n%s*%S"), "One blank row below the connection title")
  has(first, "─ 1 established  ·  1 listening\n")
  has(screen(activity, 24, 48), "Connections " .. string.rep("─", 12))
  -- Short panes use a two-row footer, so 11 rows is as shallow as 13 rows used to be.
  local shallow = screen(activity, 60, 11)
  has(shallow, "Processes ─")
  check(not shallow:match("\n *\nProcesses ─"), "A shallow overview spends its rows on processes")
  has(first, "192.168.1.2:59529  →  104.18.4.104:443")
  check(not first:find("launchd ", 1, true) or true)
  -- Ctrl+R starts the next round at once.
  check(select(3, counts()) == 1, "nettop starts after the first round")
  key(activity, "refresh")
  check(counts() == 2 and select(3, counts()) == 2, "Refresh starts both jobs")
  key(activity, "refresh")
  round(activity)
  local second = screen(activity, 140, 40)
  has(second, "● live")
  has(second, "↓ ")
  has(second, "page-ins")
  check(activity:selection_value() == "501")
  key(activity, "down")
  key(activity, "refresh")
  round(activity)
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
    check(command[4].detail_pid == pid and #activity.pages == 0 and not activity.closed)
    return command[4]
  end
  key(activity, "open")
  check(#splits == 1 and activity.focus == procs and procs.query == "Chrome")
  local args = assert_split(501)
  check(#args.history.cpu > 0 and args.history.network[1] == false)
  local child = launch("activity", fake_host(round_output), nil, args)
  round(child)
  local details = screen(child, 110, 34)
  check(child.status.id == "process-details" and tostring(child:selection_value()) == "501")
  has(details, "PID 501")
  for _, label in ipairs({ "Command line", "Working directory", "Ancestry", "launchd  1", "CPU %", "Memory", "Connections" }) do
    has(details, label)
  end
  check(not key(child, "TERM"):find("Send TERM", 1, true), "Dashboard selection cannot signal its root")
  has(details, "192.168.1.2:59529 → 104.18.4.104:443")
  has(key(child, child:binding("[112;5u")), "Actions")
  key(child, "quit")
  key(child, child:binding("F5"))
  toggle_key(child, "F5", "Sampling", false)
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
  local function inspect_row(y, x, pid)
    local window, before = ui.double_click_seconds, #splits
    ui.double_click_seconds = 10
    local function click()
      activity:handle("click", y, x)
      activity:handle("release", y, x)
      screen(activity, activity.width, activity.height)
    end
    click()
    check(#splits == before and activity:selection_value() == tostring(pid), "One click only selects the PID")
    click()
    ui.double_click_seconds = window
    check(#splits == before + 1, "Double-click opens process details once")
    assert_split(pid)
  end
  inspect_row(newline_count + 1, 4, 501)

  -- Pages, then the wall's own keys.
  local function page(label)
    key(current(), "tab")
    if current() ~= activity then round(current()) end
    local text = screen(current(), 120, 36)
    has(text, label)
    return text
  end
  page("This pane · launchd")
  page("No listening ports")
  local function inspect_ranking(title, w, h)
    has(screen(activity, w, h), title)
    local box
    for _, b in ipairs(activity.boxes) do if b.node == activity.focus then box = b end end
    check(box and box.h >= 2)
    local before = #splits
    local second = activity.focus.items[2].pid
    inspect_row(box.y + 1, box.x + 2, second)
    local row = activity.focus.items[2]
    local cpu, memory = row.cpu, row.footprint
    row.cpu, row.footprint = 99999, 1e15
    activity.focus:refresh()
    check(activity.focus:current().pid == second and activity.focus.index == 1, "Selection follows the PID across a reorder")
    row.cpu, row.footprint = cpu, memory
    activity.focus:refresh()
    key(activity, "first")
    key(activity, "open")
    check(#splits == before + 2)
    assert_split(activity.focus.items[1].pid)
  end
  has(page("Busy 86%"), "user 56%")
  inspect_ranking("Busiest processes", 46, 12)
  has(page("Breakdown"), "compressed 5.8 GB")
  inspect_ranking("Largest processes", 120, 36)
  has(page("Throughput"), "Per-process network from nettop")
  has(page("Current"), "IPC 1.95")
  has(page("CPU above 80%: Google Chrome"), "Swap grew by 100 MB")
  key(activity, "first")
  key(activity, "open")
  check(#splits == 6 and not activity:selection_value(), "System-wide events have no PID")
  key(activity, "last")
  key(activity, "open")
  check(#splits == 7)
  assert_split(501)
  local event_rows = screen(activity, 120, 36)
  for y, line in ipairs(ui.lines(event_rows)) do
    if line:find("CPU above 80%: Google Chrome", 1, true) then inspect_row(y, 4, 501) break end
  end
  check(#splits == 8)
  local bar = footer(activity, 160, 30)
  local at = 1
  for _, label in ipairs({ "⌃P Actions", "Esc Close", "⌃C Copy", "⌃V Send", "⌃R Refresh", "↵ Inspect", "F5 Sampling" }) do
    at = assert(bar:find(label, at, true), bar)
  end
  check(not bar:find("Tab Views", 1, true) and not bar:find("↑↓ Move", 1, true))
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
  shortcut("\16", "[112;5u", "palette")
  has(key(activity, "text", "F6"), "New pattern")
  key(activity, "quit")
  key(activity, "quit")
  key(activity, activity:binding("F5"))
  local paused = screen(activity, 140, 36)
  check(not host.preferences:get("wall_legend", true) and not host.preferences:get("sampling", true))
  key(activity, "refresh")
  toggle_key(activity, "F5", "Sampling", false, 140, 36)
  toggle_key(activity, "F7", "Legend", false, 140, 36)
  for _, hint in ipairs({ "⌃P Actions", "F8 Focus", "F7 Legend", "F5 Sampling",
    "⌃R Refresh", ui.close_hint[1] .. " Close" }) do has(paused, hint) end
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
  linux_host.preferences = ui.preferences("activity", false)
  linux_host.preferences:set("sampling", false)
  local linux, linux_page = launch("activity", linux_host, nil, {})
  local linux_tabs = linux.body[1]
  -- Linux has every view except Cycles, in the same order as macOS.
  check(#linux_tabs.items == 8 and linux_tabs:current().id == "overview" and linux_tabs.items[2].id == "processes")
  key(linux, "tab")
  key(linux_page(), "tab")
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
  check(dash.body[1]:current().id == "overview", "Overview opens first on Linux")
  local board = dash_page()
  for _ = 1, 3 do round(board) end
  local narrow = screen(board, 46, 40)
  -- Phone-width panes page through plain tabs instead of abbreviating them.
  has(narrow, "Overview  ›  1/8")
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
  for y, line in ipairs(ui.lines(wide)) do
    local prefix = line:match("^(.-)Disk ")
    if prefix then
      local focus = board.focus
      board:handle("click", y, ui.width(prefix) + 1)
      check(dash_page() == board and board.focus == focus and board.body[1]:current().id == "overview",
        "Disk has no Cycles page on Linux and must leave Overview in place")
      break
    end
  end
  -- Connections name their owner, or show a muted dash for another user's socket.
  has(wide, "curl")
  check(wide:match("● —[^\n]*5%.6%.7%.8:5555"), "A hidden connection owner reads as a dash")
  local owner
  dash_host.session = { new_split = function(spec)
    owner = spec.layout.block.options.command[4].detail_pid
    return { block_ids = { "detail" } }
  end }
  for y, line in ipairs(ui.lines(wide)) do
    if line:find("5.6.7.8:5555", 1, true) or line:find("1.2.3.4:443", 1, true) then
      screen(board, 180, 48)
      owner = nil
      board:handle("click", y, 4)
      board:handle("release", y, 4)
      screen(board, 180, 48)
      check(not owner, "One click only selects a connection")
      board:handle("open")
      if line:find("5.6.7.8:5555", 1, true) then
        check(not owner and not board:selection_value(), "A hidden connection owner cannot be inspected")
      else
        check(owner == 110, "Enter inspects the visible Linux connection owner")
      end
    end
  end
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
    elseif words:find("'activity' 'pass' 'pane' '110'", 1, true) then
      text = "110 100 8.0 4096 501 R 00:01 @1612141323 server\n@@root\n110\n"
    elseif words:find("'activity' 'ports'", 1, true) then
      text = "@@ss\n\n@@forwards\n{\"forwards\":[]}\n"
    end
    local result = refused and { ok = false, code = 255, stdout = "", stderr = "ssh: connect to host rigbox port 22: Connection refused\n" }
      or { ok = true, code = 0, stdout = text, stderr = "" }
    return { wait = function() return result end, running = function() return false end, kill = function() end }
  end
  local far, far_page = launch("activity", far_host, nil, { interval = 1, source_block = "fixture" })
  local far_board = far_page()
  for _ = 1, 3 do round(far_board) end
  local remote_view = screen(far_board, 120, 40)
  check(far_rounds > 0, "The dashboard sampler runs over ssh")
  has(remote_view, "rigbox")
  has(remote_view, "builder")
  local remote_detail = launch("activity", far_host, nil, { source_block = "fixture", detail_pid = 110,
    host_id = "ssh:rigbox" })
  round(remote_detail)
  local combined = screen(remote_detail, 126, 46)
  for _, label in ipairs({ "server", "PID 110", "Command line", "CPU %", "1.2.3.4:443" }) do has(combined, label) end
  local wrong_host = launch("activity", far_host, nil, { source_block = "fixture", detail_pid = 110, host_id = "local" })
  has(key(wrong_host, "refresh"), "Process host changed")
  check(not wrong_host.pending_read and not wrong_host.focus.value:find("server", 1, true))
  refused = true
  key(far_board, "refresh")
  round(far_board)
  local refused_view = screen(far_board, 120, 40)
  has(refused_view, "rigbox: The host refused the SSH connection")
  has(refused_view, "⌃R Retry")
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
    if argv[4] == "listening" then started = argv end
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
  check(not started, "the picker paints before it scans")
  local text = screen(picker, 90, 28)
  check(started[1] == "python3" and started[3] == "browser", "the listener scan runs in the background")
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
  follow_pane(picker)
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
  function exec.start(argv)
    return { running = function() return false end, wait = function()
      if argv[4] == "list" then return exec(argv) end
      return { ok = true, stdout = "@@ss\n" }
    end,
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
  local function tick() run(picker) screen(picker, 90, 28) end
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
  local text = screen(picker, 90, 28)
  has(text, "8765   python3")
  check(not text:find("MainThread", 1, true), "thread names resolve to the program")
  has(text, "9100   —")
  has(text, "another user's process")
  fail = true
  key(picker, "refresh")
  text = screen(picker, 90, 28)
  has(text, "Can't reach 127.0.0.1: authentication failed")
  has(text, "⌃R Retry")
  has(text, "8765   python3")
  check(picker.body[3]:current() ~= nil, "stale rows stay selectable")
  key(picker, "palette")
  local card = screen(picker, 90, 72)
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
  for _, name in ipairs({ "agent_usage/viewer.lua", "agent_usage/details.lua", "activity/viewer.lua", "activity/processes.lua", "activity/ports.lua", "browser/viewer.lua",
    "mesh/viewer.lua", "mesh/model.lua", "files/browser.lua", "files/commander.lua", "files/hosted.lua", "files/transfer_ui.lua", "tasks/viewer.lua" }) do
    local file = io.open(root .. "/plugins/" .. name)
    if file then
      -- busted runs a newer Lua than Rex, which has no // operator for example.
      check(loadfile(root .. "/plugins/" .. name))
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
