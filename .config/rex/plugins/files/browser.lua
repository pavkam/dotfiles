local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local viewer_panes = ui:viewer_panes(rex)
if rex.args.path_hex then
  rex.args.path = rex.args.path_hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)
end
local G = ui.glyphs
local source_block = rex.args.source_block or (rex.args.path and rex.block_id)
local move_hint, tree_hint = ui.move_hint, ui.tree_hint
local view_hint = { "F3", "View", action = "preview" }
local edit_hint = { "F4", "Edit", "success", action = "edit" }
local shortcuts = {
  title = "Files",
  { section = "Navigation" },
  { G.arrow_up .. " " .. G.arrow_down, "Move selection" },
  { tostring(G.arrow_left), "Collapse or select parent", short = "Fold / parent" },
  { tostring(G.arrow_right), "Expand or select first child", short = "Expand / child" },
  { "PgUp PgDn", "Move one page", alias = G.command .. G.arrow_up .. " " .. G.command .. G.arrow_down },
  { "Home End", "Jump to the first or last entry", short = "First / last", alias = G.command .. G.arrow_left:pad() .. G.command .. G.arrow_right },
  { "Ctrl+A", "Jump to the first entry", short = "First entry" },
  { "Backspace", "Go up one directory" },
  { section = "Files and folders" },
  { "Enter", "Toggle a folder or preview a file", short = "Open / preview" },
  { "Ctrl+D", "Open details in a pane" },
  { "F4", "Edit the file in $EDITOR", short = "Edit file", alias = "Ctrl+E" },
  { "F3", "View the selected file", short = "View file" },
  { "Ctrl+H", "Toggle hidden entries", short = "Hidden" },
  { "Ctrl+Enter", "Use this folder as the root", short = "Set root" },
  { "Ctrl+G", "Show properties" },
  { "", "Return to source directory", short = "Return to source", action = "source" },
  { "Ctrl+R", "Refresh the tree" },
  { "Type", "Fuzzy-find files and folders", short = "Find files" },
  { section = "Mouse" },
  { "Click", "Select an entry" },
  { "Double-click", "Toggle a folder or preview a file", short = "Open / preview" },
  { "Wheel", "Scroll the list" },
  { section = "Pane" },
  { "Ctrl+Space" + G.arrow_right + "f", "New Files pane" },
  { "Tab / Shift+Tab", "Switch views" },
  { "Esc", "Close Files" },
}

local keys = {
  ["\15"] = "web", ["[111;5u"] = "web",
  ["\1"] = "first", ["[97;5u"] = "first",
  ["\25"] = "yank", ["[121;5u"] = "yank",
  ["\12"] = "more", ["[108;5u"] = "more",
  F4 = "edit", F7 = "toggle_merged", F8 = "toggle_active",
}

local editor_launcher = [[
if [ -z "$EDITOR" ]; then
  printf '%s\n' 'Set EDITOR to edit files.' >&2
  exit 1
fi
exec sh -c 'exec '"$EDITOR"' "$1"' rex-files-editor "$1"
]]

local function split_below(anchor, directory, label, command, interactive)
  return ui.open_pane(rex, { anchor = anchor, cwd = directory, label = label,
    command = command, interactive = interactive })
end

local icons = rex.args.icons ~= false
local compact_max = 50
local prefs = ui.preferences("files")
local ssh_host = rex.args.ssh_host
-- Files' modules and helpers, here or in the bundle cache on another Rex host.
local function helper_dir() return ui.plugin_dir() end
local function module(name)
  return assert(loadfile(helper_dir() .. name .. ".lua"))(ui)
end
local function location(path) return { host = ssh_host, path = path } end
local fs, open_entry, open_directory, manager, panel, directory_watch
local function relaunch(options)
  options.icons = icons
  if options.path and ui.display(options.path) ~= options.path then
    options.path_hex = options.path:gsub(".", function(byte) return ("%02x"):format(byte:byte()) end)
    options.path = nil
  end
  -- Child panes on the same SSH host replay the work pane's ssh options.
  if options.ssh_host and fs and fs.ssh_options then options.ssh_options = fs.ssh_options[options.ssh_host] end
  return viewer_panes.command(options)
end
if rex.args.manager or rex.args.file_detail or ssh_host then
  fs = module("location")
  if ssh_host then fs.use_ssh_options(ssh_host, rex.args.ssh_options) end
  local panes = module("file_panes")
  if rex.args.file_detail then return panes.detail(ui, fs, rex.args) end
  open_entry = panes.opener(ui, fs, rex, split_below, relaunch)
  if rex.args.manager then
    local ops = module("operations").new(fs)
    module("archive").attach(fs, ops)
    local directories = module("directory_panes")
    open_directory = function(loc, focus, worktree_title)
      local command = directories.command(relaunch{ manager = true, path = loc.path, ssh_host = loc.host, worktree = worktree_title ~= nil,
        source_block = rex.args.work_block or source_block })
      local result, err = ui.open_pane(rex, {
        position = worktree_title and "below" or "column", ratio = 0.5, focus = focus,
        label = worktree_title or G.folder_closed + "Files", command = command,
      })
      return result and result.block_ids[1] or nil, err
    end
    local registry = directories.new(rex, fs, ui, open_directory)
    local start = ui.reload_state and ui.reload_state.location or location(assert(rex.args.path))
    if not ui.reload_state and rex.args.start_from then
      local origin = registry.get(rex.args.start_from)
      if origin then
        start = origin.loc
      end
    end
    ssh_host = start.host
    directory_watch = module("watch").new(ui, fs, rex)
    manager, panel = module("commander").new(ui, fs, ops, {
      preferences = prefs,
      restored = ui.reload_state,
      icons = icons, start = start, select = not ui.reload_state and rex.args.select, open = open_entry, places = module("places").new(fs),
      panes = registry, transfer_ui = module("transfer_ui").new(ui, fs, icons),
      watch = directory_watch,
    })
  end
end

local function open_file_pane(view, file, label, command, interactive)
  local anchor = rex.block_id
  local directory = file:match("^(.*)/[^/]+$") or view:directory()
  local _, err = split_below(anchor, directory == "" and "/" or directory, label, command, interactive)
  if err then
    view.message = "Cannot open pane: " .. err
    return nil, view.message
  end
end

local function preview(view, entry)
  if ssh_host then
    local ok, err = open_entry("preview", location(entry.path), entry)
    view.message = err
    return ok, err
  end
  local file = entry.path
  if not ui.here():which("leaf") then
    view.message = "Install Leaf on this host to preview files"
    return nil, view.message
  end
  return open_file_pane(view, file, ui.pane_title(G.magnifier + "Preview", entry.name), { "leaf", "open", file })
end

local function edit(view, entry)
  if ssh_host then
    local _, err = open_entry("edit", location(entry.path), entry)
    view.message = err
    return
  end
  local file = entry.path
  -- The interactive login shell loads EDITOR from the host's shell configuration.
  open_file_pane(view, file, ui.pane_title(G.pencil_tip + "Editor", entry.name), { "sh", "-c", editor_launcher, "rex-files", file }, true)
end

local files

-- Keep all Git invocations on the same host and in the directory shown by Files.
-- No shell interpolation, background fetches, optional index writes or external diff tools.
local app, repo
local unpack = table.unpack or unpack
-- Over SSH, building the command looks for a live master first. exec is that of the
-- query, effect or read that runs the command, so the look waits there too.
local function git_argv(exec, path, ...)
  local argv = { "git", "--no-pager", "--no-optional-locks", "-C", path,
    "-c", "color.ui=false", "-c", "log.showSignature=false", "-c", "core.fsmonitor=false", ... }
  return ssh_host and assert(fs.command(location(path), argv, nil, exec)) or argv
end

-- One Git read as a function(exec), for a query or a search.
local function git_read(timeout, path, ...)
  local args, count = { ... }, select("#", ...)
  return function(exec)
    return exec(git_argv(exec, path, unpack(args, 1, count)), { timeout = timeout })
  end
end

local function run_git(exec, path, ...)
  local result, err = exec(git_argv(exec, path, ...), { timeout = 5 })
  if not result or not result.ok then
    return nil, err or (result.stderr or ""):match("[^\r\n]+") or "Git command failed"
  end
  return result.stdout
end

-- git show arguments for a commit summary. NULs separate commit fields from
-- Git's file statistics, even if the message contains tabs, newlines, or text
-- that looks like a diff.
local function show_args(id)
  return { "show", "--no-ext-diff", "--no-textconv", "--no-color", "--no-notes",
    "--format=%H%x00%an%x00%at%x00%B%x00", "--diff-merges=first-parent",
    "-z", "--numstat", "--shortstat", "--summary", id, "--" }
end

local function patch_args(id, path, previous)
  local args = { "show", "--no-ext-diff", "--no-textconv", "--no-color", "--no-notes",
    "--format=", "--diff-merges=first-parent", "--patch", id, "--" }
  if previous then args[#args + 1] = ":(literal)" .. previous end
  if path then args[#args + 1] = ":(literal)" .. path end
  return args
end

local function patch_rows(raw)
  if raw == "" then return { { { "No changes in this commit", "muted" } } } end
  local rows = {}
  for line in (raw .. "\n"):gmatch("(.-)\n") do
    local style
    if line:match("^diff %-%-git ") then style = "title"
    elseif line:match("^@@") then style = "accent"
    elseif line:match("^%+") then style = "success"
    elseif line:match("^%-") then style = "danger" end
    rows[#rows + 1] = style and { { line, style } } or line
  end
  return rows
end

local open_diff
local function diff_controls(page, enabled)
  page.send_with_ctrl_p = enabled
  page.copy_label = enabled and "Copy diff" or "Copy commit SHA"
  page.send_label = enabled and "Send diff to work pane" or "Send commit SHA to work pane"
  page.footer_order = enabled and { "F1", "Esc", "Ctrl+C", "Ctrl+P", "Ctrl+R", "Enter", "Ctrl+O" }
    or { "Ctrl+P", "Esc", "Ctrl+C", "Ctrl+V", "Ctrl+R", "Enter", "Ctrl+O" }
end

local function patch_value(raw)
  if raw and raw ~= "" then return raw end
  return nil, "No diff to copy"
end

local function changed_file(sha, path, previous, added, removed, on_open)
  local delta = added == "-" and { { "Binary", "muted" } }
    or { { "+" .. added, "success", align = "right" }, { G.minus .. removed, "danger", align = "right" } }
  local glyph = ui.file_style{ file = true, name = path:match("[^/]+$") or path }
  local label = ui.display(previous and previous .. " " .. G.arrow_right + path or path)
  return { id = sha .. "\0" .. path, path = path, commit = sha,
    icon = icons and glyph.icon or "", icon_style = glyph.color,
    label = label, label_style = "accent", cells = delta, on_open = on_open }
end

-- Returns sha, author, date, body, changed-file items and summary paragraphs.
local function parse_commit(raw)
  local sha, author, date, body, stats = raw:match("^([^%z]+)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z(.*)$")
  if not sha then return end
  body = body:gsub("\r\n", "\n"):gsub("\n+$", "")
  local files, summary = {}, {}
  -- -z keeps the literal paths, including tabs, quotes and the two sides of a rename.
  local records = ui.lines(stats:gsub("^%z?\n?", ""), "\0", true)
  local i = 1
  while i <= #records do
    local added, removed, path = records[i]:match("^([%d-]+)\t([%d-]+)\t(.*)$")
    if not path then
      for line in records[i]:gmatch("[^\r\n]+") do
        summary[#summary + 1] = { { line:gsub("^ ", ""), "muted" } }
      end
    else
      local previous
      if path == "" then
        previous, path, i = records[i + 1], records[i + 2], i + 2
        if not path then break end
      end
      files[#files + 1] = changed_file(sha, path, previous, added, removed,
        function() open_diff{ sha = sha, path = path, previous = previous, label = sha:sub(1, 8) } end)
    end
    i = i + 1
  end
  if #files == 0 and #summary == 0 then summary[1] = { { "No files changed", "muted" } } end
  return sha, author, date, body, files, summary
end

-- Registry glyphs: the active set with icons on, plain Unicode without them.
local function icon(kind) return ui.glyph(kind, not icons and "unicode" or nil) end
local branch_icon = icon("branch")
local folder_icon = icon("folder")
local commit_icon = icon("commit")
local directory, message, hosted
-- The Files backend where the files are: over SSH through location.lua.
local function files_backend(path)
  return fs and fs.backend(location(path)) or { exec = rex.exec }
end
local function new_host()
  if not rex.json then return end
  local module = dofile(helper_dir() .. "hosted.lua")
  return module.new(ui, rex, files_backend("/"), ssh_host, function() return app end)
end
local active, pages, badges = "files", {}, {}
-- Feedback goes to the visible page's shared notice. message keeps the last
-- text for callers that return it as an error.
local early
local function notice(text, kind)
  if not text then return end
  message = text
  local page = manager and active == "files" and manager or app
  if page and page.notify then page:notify(text, kind or "error") else early = { text, kind or "error" } end
end

-- What Git says about a folder: its repository, the files that changed and the
-- provider of its remote. Each is a query, so moving, refreshing and drawing never
-- wait. An answer for another folder, repository or host is never shown.

-- stdout, or false, what Git said and its exit code when it refused, or nil and a
-- reason when it never answered.
local function ask_git(exec, path, ...)
  local result, err = exec(git_argv(exec, path, ...), { timeout = 5 })
  if result and result.ok then return result.stdout end
  local said = result and (result.stderr or ""):match("[^\r\n]+")
  if not result and err and err:find("executable file not found", 1, true) then return false, err, 127 end
  if result and result.code ~= 255 and result.code ~= -1 and not result.timed_out then
    return false, said, result.code
  end
  return nil, err or said or "Git did not answer"
end

local function run_there(exec, path, argv)
  if ssh_host then argv = assert(fs.command(location(path), argv, nil, exec)) end
  return exec(argv, { timeout = 5 })
end

-- Git exits with 128 outside a repository, and also when it cannot read one.
-- Its words tell them apart, asked for in English when they are not known ones.
-- Without a work tree, as inside .git, there is nothing to show. Otherwise a
-- repository known before is gone only when its .git is.
local function no_repository(exec, path, said, code, known)
  if code == 127 then return not known end -- no Git there
  local outside, bare = "not a git repository (or any", "must be run in a work tree"
  local function says(words) return said ~= nil and said:find(words, 1, true) ~= nil end
  if not says(outside) and not says(bare) then
    local plain = run_there(exec, path, { "env", "LC_ALL=C", "git", "-C", path, "rev-parse",
      "--show-toplevel", "--is-inside-work-tree" })
    said = plain and plain.stderr
  end
  if says(bare) then return true end
  if not says(outside) then return false end
  if not known then return true end
  local left = run_there(exec, known, { "test", "-e", known:gsub("/$", "") .. "/.git" })
  return left ~= nil and left.code == 1
end

local function repo_query(path)
  return { key = { "files", "repo", ssh_host or false, path }, stale = 2, pulse = false, fetch = function(exec, context)
    if not rex.exec then return false end
    local known = context.data and context.data.root or repo and repo.root
    local found, err, code = ask_git(exec, path, "rev-parse", "--show-toplevel", "--is-inside-work-tree")
    if found == nil then return nil, err end
    if not found then
      if no_repository(exec, path, err, code, known) then return false end
      return nil, err or "Git cannot read this repository"
    end
    local root = found:match("^(.-)\ntrue\n$")
    if not root then return false end
    local head, problem, refused = ask_git(exec, root, "symbolic-ref", "--quiet", "--short", "HEAD")
    -- Only exit code 1 says that HEAD is no branch.
    if head == nil or head == false and refused ~= 1 then return nil, problem or "Git cannot read HEAD" end
    local detached = not head
    head = head or ask_git(exec, root, "rev-parse", "--short", "HEAD") or "HEAD"
    return { root = root, head = head:gsub("\n$", ""), detached = detached }
  end }
end

local function status_query(root, enabled)
  return { key = { "files", "status", ssh_host or false, root }, stale = 2, enabled = enabled, pulse = false,
    fetch = function(exec)
      -- With renames disabled each NUL-delimited record has exactly one path.
      local raw, err = run_git(exec, root, "status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=normal")
      if not raw then return nil, err end
      local marks, base = {}, root:gsub("/$", "") .. "/"
      for change, path in raw:gmatch("([ MADRCUT?!][ MADRCUT?!]) ([^%z]+)%z") do
        local conflict = change:find("U") or change == "DD" or change == "AA"
        local code = conflict and "U" or change:match("%S")
        if code then
          local color = (code == "D" or code == "U") and "danger" or code == "M" and "warning" or "success"
          path = path:gsub("/$", "")
          marks[base .. path] = { code, color }
          for i in path:gmatch("()/") do
            local parent = base .. path:sub(1, i - 1)
            marks[parent] = marks[parent] or { tostring(G.dot), "warning" }
          end
        end
      end
      return marks
    end }
end

local function provider_query(root, head)
  return { key = { "files", "provider", ssh_host or false, root, head }, stale = 300, pulse = false,
    fetch = function(exec)
      local found = new_host()
      if not found then return false end
      return found:detect(root, head, exec)
    end }
end

-- The same for a pane that does not know the branch yet.
local function head_provider_query(root)
  return { key = { "files", "provider of HEAD", ssh_host or false, root }, stale = 300, retry = 0, pulse = false,
    fetch = function(exec)
      local head, err, code = ask_git(exec, root, "symbolic-ref", "--quiet", "--short", "HEAD")
      -- Only exit code 1 says that HEAD is no branch.
      if head == nil or not head and code ~= 1 then return nil, err or "Git cannot read HEAD" end
      head = head and head:gsub("\n$", "") or ""
      local project, problem = new_host():detect(root, head, exec)
      if project == nil then return nil, problem end
      return { project = project, head = head }
    end }
end

local switch, update_tabs, tabs_index, refs_moved
local opening -- a pane that starts on the Git Log waits for its repository
local function facts_pages() return manager and { manager, app } or { app } end

local function show_status(marks, result)
  if marks then badges = marks end
  if result.error then notice(result.error) end
end

local function same_project(a, c)
  return a == c or a and c and a.host == c.host and a.path == c.path and a.remote == c.remote
end

-- failed is why nobody knows yet whether the repository has a provider, and stays
-- in the headings. The reason is said once each time somebody waits for the
-- answer: asked is set for another repository and by Ctrl+R, not by a quiet try.
local lookup = {}
local function say_lookup(page)
  local state = lookup.asked and page:observed("files.provider")
  -- Reading fetching also asks for a frame when a try ends with the same words.
  if not state or state.fetching or state.status == "loading" then return end
  lookup.asked = nil
  if state.error then notice("Provider unavailable" + G.sep + state.error, "warning") end
end

local function show_provider(project, result)
  if not repo then return end
  lookup.failed = project == nil and not hosted and result.error or nil
  if project == nil then return end
  if hosted and same_project(project, hosted.project or false) then
    hosted.head = repo.head
    return
  end
  if active == "hosted" and app then app:end_source() end
  if hosted then hosted:cancel() end
  hosted, pages.hosted = new_host(), nil
  if hosted and project then hosted.project, hosted.head = project, repo.head end
  -- Branches and worktrees name the branch on the provider.
  for _, tab in ipairs({ "branches", "worktrees" }) do
    if pages[tab] and pages[tab].answer then pages[tab]:show(pages[tab].answer) end
  end
  update_tabs()
  if active == "hosted" then switch(tabs_index())
  elseif active ~= "files" and project then hosted:activity() end
end

-- Only the file list shows the status, so only that keeps it fresh.
local function observe_facts()
  local list = manager or app
  if repo then list:observe("files.status", status_query(repo.root, active == "files"), show_status)
  else list:unobserve("files.status") end
  for _, page in ipairs(facts_pages()) do
    if repo then page:observe("files.provider", provider_query(repo.root, repo.head), show_provider)
    else page:unobserve("files.provider") end
  end
end

local function show_repo(found, result)
  if result and result.error then
    -- Git gave no answer or could not read. What is known about this folder stays.
    if opening then
      opening = nil
      switch(1)
    end
    notice(result.error)
    return
  end
  local had, same = repo ~= nil, found and repo and repo.host == ssh_host and repo.root == found.root
  if not same then
    -- What a search in a Git tab found belongs to the repository that is left.
    if active ~= "files" then app:end_source() end
    pages, badges = {}, {}
    if hosted then hosted:cancel() end
    hosted, lookup.failed, lookup.asked = nil, nil, found and true or nil
  end
  local moved = same and repo.head ~= found.head
  repo = found and { root = found.root, host = ssh_host, head = found.head, detached = found.detached } or nil
  if moved then refs_moved() end
  observe_facts()
  if opening and result then
    opening = nil
    switch(repo and 2 or 1)
    if not repo then notice("Not in a Git working tree", "warning") end
  elseif active ~= "files" then
    if not same then switch(tabs_index()) end
  elseif had ~= (repo ~= nil) or not app.body then switch(1)
  else update_tabs() end
end

-- Ask about the folder on screen. Inside the same repository its tabs, branch and
-- marks stay until the answer is there, and elsewhere they go at once.
local function follow_folder()
  local path, host = files:directory(), ssh_host
  if panel then path, host = panel.loc.path, panel.loc.host end
  -- The pane's own folder has no name until its first listing.
  if not path or path == "" or directory == path and ssh_host == host then return end
  local inside = repo and repo.host == host
    and (path == repo.root or path:sub(1, #repo.root + 1) == repo.root:gsub("/$", "") .. "/")
  -- The manager ends its own search when its folder changes.
  if directory and not manager then app:end_source() end
  directory, ssh_host = path, host
  if not inside then show_repo(false) end
  for _, page in ipairs(facts_pages()) do page:observe("files.repo", repo_query(path), show_repo) end
end

local function copy(value)
  if not value then return end
  local owner = manager and active == "files" and manager or app
  owner:copy_value(value)
end

local next_log_time
local function expire_notice(_, now)
  local updated = false
  if next_log_time and now >= next_log_time then next_log_time, updated = nil, true end
  if early and app then
    local text, kind = early[1], early[2]
    early = nil
    app:notify(text, kind)
    return true
  end
  return updated
end

local function open_viewer(label, options)
  if manager and options.worktree then
    local id, err = open_directory(location(options.path), true, label)
    if not id then notice(err or "Cannot open Files pane") end
    return id, err
  end
  options.ssh_host = ssh_host
  local cwd = not ssh_host and options.path or nil
  local _, err = split_below(rex.block_id, cwd, label, relaunch(options))
  if err then
    notice("Cannot open " .. label .. ": " .. err)
    return nil, message
  end
end

-- What git show says about a commit, which never changes. No text stays after its
-- pane.
local function show_query(name, args, ...)
  return { key = { "files", name, ssh_host or false, repo.root, ... }, stale = math.huge, retry = 0, keep = 0,
    fetch = function(exec)
      local result, err = git_read(20, repo.root, unpack(args))(exec)
      if result and result.ok then return { text = result.stdout } end
      return nil, err or (result and (result.stderr or ""):match("[^\r\n]+")) or "Cannot read this commit"
    end }
end
local function patch_query(target)
  return show_query("patch", patch_args(target.sha, target.path, target.previous), target.sha, target.path or false,
    target.previous or false)
end

-- Launch with file identifiers only. The reader loads the patch on its
-- own host, so large diffs never travel in the split request.
function open_diff(target)
  return open_viewer(ui.pane_title(G.plusminus + "Diff", target.label, target.path),
    { path = repo.root, file_diff = target, project = target.number and hosted.project })
end

if rex.args.file_diff then
  local target = rex.args.file_diff
  local reader = ui.rich_text{ paragraphs = { "Loading…" } }
  local patch, failed
  if rex.args.project then
    hosted = new_host()
    hosted.project = rex.args.project
  end
  repo = { root = assert(rex.args.path) }
  local function show(answer, result)
    failed = result.error
    if answer and answer.text then
      patch = answer.text
      local rows = patch_rows(patch)
      if answer.truncated then rows[#rows + 1] = { { "… Patch truncated", "warning" } } end
      reader:set_content(rows, true)
    elseif failed then
      reader:set_content{ { { failed, "warning" } } }
    end
  end
  app = ui.app{
    host = rex, focus = reader,
    on_refresh = function() if hosted then hosted:retry() end end,
    body = ui.column{ ui.status{ segments = function()
      return { { text = "Diff" }, { text = failed and patch and "Not up to date" + G.sep + failed or target.label },
        { text = ui.display(target.path or "All files"), tail = true } }
    end }, reader },
    selection_value = function() return patch_value(patch) end,
    counter = function(owner) return reader:counter(owner.width) end,
    shortcuts = ui.reader_shortcuts{ title = "Diff" },
  }
  diff_controls(app, true)
  app:observe("files.patch", hosted and hosted:patch_query(target) or patch_query(target), show)
  return app:run{ id = "file-diff", app = "rex-files" }
end

local function open_hosted(item)
  local prefix = ({ group = G.chain, review = G.shuffle, issue = G.pushpin, run = G.cog })[item.kind] or G.page
  local label = item.kind == "group" and ui.pane_title(prefix + item.title)
    or ui.pane_title(prefix + hosted:tag(item), item.title)
  return open_viewer(label,
    { path = repo.root, project = hosted.project, hosted_item = item })
end

local function open_related(items, sha, branch, subject, commit_refs)
  if not sha and not branch then return notice("Select a commit or branch", "info") end
  if #items == 0 and hosted and hosted:loading(commit_refs and "files.related") then
    return notice("Loading related activity…", "info")
  end
  open_hosted({ kind = "group", section = "related", title = "Related" + G.sep + (branch or sha:sub(1, 8)),
    sha = sha, branch = branch, subject = subject, commit_refs = commit_refs, items = items })
end

local function related_sha(view, item)
  if not hosted or not hosted.project or not item or item.children or item.more then return end
  if view == "log" then return item.id end
  if view == "worktrees" then return item.HEAD end
  if view == "branches" then return item.hash end
end

local function activity_for(view, item)
  local sha = related_sha(view, item)
  if not sha then return {} end
  return hosted:related(sha, item.host_branch, item.subject), sha, item.host_branch, item.subject
end

local function hosted_branch(ref)
  if not hosted or not hosted.project or not ref then return end
  local prefix = hosted.project.remote .. "/"
  if ref:sub(1, #prefix) == prefix then return ref:sub(#prefix + 1) end
end

-- Opens a web page from a page of this viewer, which shows a failure. Another
-- press waits for the answer. After a lost one the page may be open, so only the
-- user asks again.
local function open_web(url, page)
  if not url or url == "" then return page:notify("No web page available", "warning") end
  page.web = page.web or page:mutation{
    scope = "files web page", closing = "Opening the web page…",
    run = function(exec, address)
      local result, err = exec({ "rex", "open", address }, { timeout = 5 })
      if result and result.ok then return true end
      local refused = err and err:find("executable file not found", 1, true)
      if result then refused = not result.timed_out and (result.code or -1) > 0 end
      return nil, refused and "Cannot open the web page" or "Could not confirm that the web page opened"
    end,
  }
  if not page.web.pending then page.web:run(url) end
end

local function open_commit(item)
  local context = hosted and hosted:related(item.id, nil, item.subject) or {}
  return open_viewer(ui.pane_title(G.puzzle + "Commit", item.hash, item.subject), { path = repo.root, commit_id = item.id,
    project = hosted and hosted.project, hosted_context = context })
end

if rex.args.hosted_item then
  repo = { root = assert(rex.args.path) }
  hosted = new_host()
  hosted.project = rex.args.project
  local function review_commit(row, page)
    page:effect("commit", function(exec)
      -- Forks and shallow clones may have no local object for a PR commit.
      local result = git_read(5, repo.root, "cat-file", "-e", row.id)(exec)
      local _, err
      if result and result.ok then
        _, err = open_commit{ id = row.id, hash = row.id:sub(1, 8), subject = row.subject }
      else
        _, err = open_hosted{ kind = "revision", number = row.id, title = row.subject, url = row.url }
      end
      if err then page:notify(err, "error") end
    end)
  end
  return hosted:detail(rex.args.hosted_item, open_hosted, open_web,
    { file = changed_file, diff = open_diff, commit = review_commit })
end

local function open_log(ref, label)
  return open_viewer(ui.pane_title(G.scroll + "Git Log", label), { path = repo.root, log_ref = ref, log_label = label })
end

if rex.args.commit_id then
  repo = { root = assert(rex.args.path) }
  local id = rex.args.commit_id
  local commit_refs = ""
  local related, remote_error, related_loaded = rex.args.hosted_context or {}
  if rex.args.project then
    hosted = new_host()
    hosted.project = rex.args.project
  end
  local overview = ui.rich_text{ word_wrap = true, paragraphs = { "Loading…" } }
  local diff = ui.rich_text{ paragraphs = { "Loading…" } }
  local tabs = ui.tabs{ compact = ui.compact, icons = icons, focusable = false, items = {
    { label = "&Overview", icon = icon("commit") },
    { label = "&Diff", icon = icon("diff") },
  } }
  local view = overview
  local document, authored, date_field, next_date, links_section, overview_dirty
  local shown -- what Git said about the commit on screen
  local function overview_rows()
    date_field.value, next_date = ui.timestamp(authored)
    if links_section then
      local fields = {}
      for _, row in ipairs(related) do
        fields[#fields + 1] = { label = hosted:tag(row), value = { hosted:status(row.state), "  ", row.title } }
      end
      links_section.fields = fields
      local empty = #related == 0 and (related_loaded and "No related activity" or "Loading related…")
      links_section.paragraphs = remote_error and { { { remote_error, "warning" } } }
        or empty and { { { empty, "muted" } } } or nil
    end
    overview_dirty = false
    return ui.detail_document(document)
  end
  local function parse_overview(raw)
    local sha, author, date, body, files, summary = parse_commit(raw)
    if not sha then return nil end
    if hosted then
      local refs = hosted:issue_refs(body)
      commit_refs = table.concat(refs, ",", 1, math.min(8, #refs))
    end
    local title, rest = body:match("^([^\n]*)\n?(.*)$")
    local paragraphs = { { { title ~= "" and title or "(No commit subject)", "title" } } }
    if rest ~= "" then paragraphs[#paragraphs + 1] = rest end
    local sections = { { title = "Message", paragraphs = paragraphs } }
    if hosted then
      links_section = { title = hosted.project.provider }
      sections[#sections + 1] = links_section
    end
    sections[#sections + 1] = { title = "Changed files", items = files, paragraphs = summary }
    authored, date_field = tonumber(date) or date, { icon = tostring(G.clock), label = "Date" }
    return { fields = { { icon = commit_icon, label = "Commit", value = sha },
      { icon = tostring(G.person), label = "Author", value = author }, date_field }, sections = sections }
  end
  -- The message of the commit names the issues to ask for.
  local function observe_related()
    if not hosted or not document then return end
    hosted:commit(id, related, function(data)
      related, remote_error, related_loaded = data.items, data.error, true
      overview_dirty = true
      if view == overview and not overview:selection() and not app.grab then
        overview:set_content(overview_rows(), true)
      end
    end, commit_refs)
  end
  -- A failure takes the place of the text only when there is none.
  local function show_failure(reader, answer, err)
    if answer then notice("Not up to date" + G.sep + err)
    else reader:set_content{ { { err, "warning" } } } end
  end
  local function show_overview(answer, result)
    if answer and answer.text ~= shown then
      shown, document = answer.text, parse_overview(answer.text)
      if document then overview:set_content(overview_rows(), true)
      else overview:set_content{ { { "Cannot read commit details", "warning" } } } end
    end
    if result.error then show_failure(overview, answer, result.error) end
    observe_related()
  end
  local function show_patch(answer, result)
    if answer and answer.text ~= diff.patch then
      diff.patch = answer.text
      diff:set_content(patch_rows(diff.patch), true)
    end
    if result.error then show_failure(diff, answer, result.error) end
  end
  -- The tab that is not on screen keeps its answer, but nothing is read for it.
  local function observe_commit()
    local about = show_query("commit", show_args(id), id)
    about.enabled = view == overview
    app:observe("files.commit", about, show_overview)
    if view == diff or diff.patch then
      local patch = patch_query{ sha = id }
      patch.enabled = view == diff
      app:observe("files.patch", patch, show_patch)
    else app:unobserve("files.patch") end
  end
  function tabs:on_change(_, index)
    -- Its last answer stays, and comes back with the overview.
    if hosted and index ~= 1 then hosted:cancel() end
    app.pulse_start = nil
    view = index == 1 and overview or diff
    app.body[2], app.focus = view, view
    diff_controls(app, view == diff)
    observe_commit()
    if view == overview then observe_related() end
  end
  app = ui.app{
    compact_max = compact_max, navigation_hints = false,
    body = ui.column{ tabs, overview }, focus = overview, keys = keys,
    hints = function()
      local list = { { tostring(G.key_enter), view == overview and "Diff" or "Overview", action = "open" } }
      if hosted and (#related > 0 or not hosted:loading("files.related")) then
        list[#list + 1] = { G.key_ctrl + "O", "Related " .. G.arrow_down, "info", action = "web" }
      end
      return list
    end,
    counter = function(self)
      return hosted and hosted:loading("files.related") and "Loading related…" or view:counter(self.width)
    end,
    on_refresh = function() if hosted then hosted:retry() end end,
    on_tick = function(self, now)
      local dirty = expire_notice(self, now)
      if document and view == overview and (overview_dirty or (next_date and now >= next_date))
          and not overview:selection() and not self.grab then
        overview:set_content(overview_rows(), true)
        return true
      end
      return dirty
    end,
    selection_value = function()
      if view == diff then return patch_value(diff.patch) end
      return id
    end,
    shortcuts = ui.reader_shortcuts{ title = "Commit", { "Tab / Shift+Tab", "Switch between Overview and Diff", short = "Switch tabs" },
      { G.arrow_up .. " " .. G.arrow_down, "Select a changed file", short = "Changed files" },
      { "Double-click / Enter", "Open the selected file diff in a pane", short = "Diff" },
      { "Ctrl+O", "Open related reviews, issues and CI runs", short = "Related activity" },
      { "Ctrl+R", "Refresh the current view", short = "Refresh" }, { "Ctrl+Y", "Copy the commit ID" } },
    on_layout = function(_, _, height)
      tabs.hidden, tabs.height = height < 2, height >= 4 and 2 or 1
    end,
    on_key = function(_, key, y, x)
      if key == "idle" then return false end
      message = nil
      if key == "open" and view == overview then
        if overview:field_action() then return overview:handle(key) end
        open_diff{ sha = id, label = id:sub(1, 8) }
        return true
      end
      if key == "tab" or key == "backtab" or key == "open"
        or (key == "click" and not tabs.hidden and y == 1) then
        return tabs:handle(key, y, x)
      elseif key == "web" and hosted then open_related(related, id, nil, nil, commit_refs)
      elseif key == "yank" then copy(id)
      else return false end
      return true
    end,
  }
  diff_controls(app, false)
  observe_commit()
  return app:run{ id = "commit-view", app = "rex-commit" }
end

-- Git computes the lane layout. Preserve merge and collapse rows rather than
-- trying to infer ancestry from whichever commits fit in the viewport.
local graph_chars = { ["*"] = G.dot, ["|"] = "│", ["\\"] = "╲", ["/"] = "╱", ["-"] = "─", ["."] = "╮", ["_"] = "─" }
local colors = { "accent", "special", "success", "warning", "info", "danger" }
local function graph(raw, width)
  local parts = {}
  local limit = math.max(2, math.floor(width / 3))
  for i = 1, math.min(#raw, limit) do
    local c = raw:sub(i, i)
    local lane = math.floor(i / 2) % #colors + 1
    parts[#parts + 1] = { tostring(graph_chars[c] or c), c == "*" and "focus" or colors[lane] }
  end
  if #raw > limit then parts[#parts + 1] = { "… ", "muted" } end
  return parts
end

-- One row per commit in wide or short panes: graph, subject and refs on the
-- left, hash, author and age on the right. Graph link rows keep merges drawn.
local log_columns = {
  { key = "subject", min = 12, format = function(subject, item, width, selected)
    local row = graph(item.lane, width)
    row[#row + 1] = { subject, selected and "selected" or "title" }
    if item.refs ~= "" and width - ui.measure(row) >= 6 then
      row[#row + 1] = { "  " .. branch_icon .. " " .. item.refs:gsub("HEAD %-> ", "HEAD " .. G.arrow_right:pad()), "success" }
    end
    return row
  end },
  { key = "hash", width = 8, style = "warning" },
  { key = "author", width = 18, style = "accent" },
  { key = "age", width = 10, align = "right", style = "muted" },
}
local function compact_commit_rows(item, w, filtered)
  local links = filtered and {} or item.links
  local date, due = ui.timestamp(item.date, { width = 10 })
  if due then next_log_time = math.min(due, next_log_time or due) end
  local rows = { { columns = log_columns, column_gap = 4, item = {
    lane = filtered and "* " or item.graph, subject = item.subject, refs = item.refs,
    hash = item.hash:sub(1, 8), author = item.author, age = date,
  } } }
  for n = 1, #links do rows[#rows + 1] = graph(links[n], w) end
  return rows
end

local function commit_rows(item, w, selected, filtered, height)
  if item.more then return ui.load_more_row("100 older") end
  local lane = filtered and "* " or item.graph
  if ui.compact() then
    local row = graph(lane, w)
    row[#row + 1] = { item.subject, selected and "selected" or "title" }
    return { row }
  end
  if w >= 110 or (height and height < 16 and w >= 64) then return compact_commit_rows(item, w, filtered) end
  local continuation = filtered and "  " or lane:gsub("%*", item.root and " " or "|")
  local links = filtered and {} or item.links
  local title = graph(lane, w)
  title[#title + 1] = { item.subject, selected and "selected" or "title" }
  local meta = graph(item.refs == "" and links[1] or continuation, w)
  local short = item.hash:sub(1, 8)
  meta[#meta + 1] = { short .. "  ", "warning" }
  local date, due = ui.timestamp(item.date, { width = 10 })
  if due then next_log_time = math.min(due, next_log_time or due) end
  meta[#meta + 1] = { ui.fit_head(item.author, math.max(4, w - ui.measure(meta) - ui.width(date) - 3)), "accent" }
  meta[#meta + 1] = { " " .. G.sep + date, "muted" }
  local rows = { title, meta }
  local marks = hosted and hosted:badges(item.id, nil, item.subject)
  if marks and #marks > 0 then
    local line = graph(continuation, w)
    for _, mark in ipairs(marks) do line[#line + 1] = mark end
    rows[#rows + 1] = line
  end
  if item.refs ~= "" then
    local refs = graph(links[1] or continuation, w)
    refs[#refs + 1] = { branch_icon .. " " .. item.refs:gsub("HEAD %-> ", "HEAD " .. G.arrow_right:pad()), "success" }
    rows[#rows + 1] = refs
  end
  for n = 2, #links do rows[#rows + 1] = graph(links[n], w) end
  return rows
end

local log_format = "--format=%x00%H%x00%P%x00%h%x00%an%x00%at%x00%D%x00%s"
local function parse_log(raw, limit)
  local items, last = {}
  for line in raw:gmatch("[^\n]+") do
    local lane, sha, parents, hash, author, date, refs, subject =
      line:match("^(.-)%z(%x+)%z([^%z]*)%z(%x+)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z(.*)$")
    if sha then
      if #items == limit then
        items[#items + 1] = { id = "more", more = true }
        break
      end
      last = { id = sha, hash = hash, author = author, date = tonumber(date) or date, subject = subject, refs = refs,
        graph = lane, root = parents == "", merge = parents:find(" ", 1, true) ~= nil,
        links = {}, search = table.concat({ sha, author, refs, subject }, " ") }
      items[#items + 1] = last
    elseif last then
      last.links[#last.links + 1] = line
    end
  end
  return items
end

local git_footer = ui.action_order{ search_first = true, "Ctrl+D", "Ctrl+M", "Ctrl+A", "F7" }

-- A new row array means the data, filter or tree folds changed. Moving the
-- selection and resizing only need to format the cached totals.
local summary = ui.summary()
local function git_metrics(tab, view)
  if view.metric_rows == view.rows then return view.metrics end
  local metrics, total = {}, 0
  local function add(icon, style, value, label, short)
    metrics[#metrics + 1] = { icon = icon, style = style, value = tostring(value), label = label, short = short }
  end
  if tab == "log" then
    local authors, people, merges = {}, 0, 0
    for _, item in ipairs(view.items) do
      if not item.more then
        total = total + 1
        if not authors[item.author] then authors[item.author], people = true, people + 1 end
        if item.merge then merges = merges + 1 end
      end
    end
    local more = #view.items > total
    add("commit", "accent", total .. (more and "+" or ""), total == 1 and not more and "commit" or "commits", "cmt")
    add("author", "info", people, people == 1 and "author" or "authors", "auth")
    if merges > 0 then add("merge", "special", merges, merges == 1 and "merge" or "merges", "mrg") end
  elseif tab == "worktrees" then
    local detached, locked, prunable = 0, 0, 0
    total = #view.items
    for _, item in ipairs(view.items) do
      if not item.branch and not item.bare then detached = detached + 1 end
      if item.locked then locked = locked + 1 end
      if item.prunable then prunable = prunable + 1 end
    end
    add("worktree", "accent", total, total == 1 and "worktree" or "worktrees", "wt")
    if detached > 0 then add("commit", "info", detached, "detached", "det") end
    if locked > 0 then add("pin", "warning", locked, "locked", "lock") end
    if prunable > 0 then add("warning", "danger", prunable, "prunable", "prune") end
  elseif tab == "branches" then
    total = view.locals + view.remotes
    add("branch", "accent", view.locals, "local", "loc")
    add("remote", "info", view.remotes, "remote", "rem")
  else
    local function section(key, icon, style, label, short)
      local group = hosted.data[key]
      local count = #group.items
      total = total + count
      local value = group.error and count == 0 and "?" or count .. (group.next_cursor and "+" or "")
      add(icon, style, value, label .. (value == "1" and "" or "s"), short)
    end
    local github = hosted.project.provider == "GitHub"
    section("reviews", "review", "special", github and "PR" or "MR", github and "PR" or "MR")
    section("issues", "issue", "info", "issue", "iss")
    section("runs", "run", "success", github and "run" or "pipeline", "ci")
  end
  local shown = 0
  for _, row in ipairs(view.rows) do
    local item = row.item
    if not item.children and not item.more and item.kind ~= "notice" then shown = shown + 1 end
  end
  if shown < total then add("visible", "bright", shown, "shown", "vis") end
  view.metric_rows, view.metrics = view.rows, metrics
  return metrics
end

local function git_selection(tab, item, w)
  if not item or item.kind == "notice" then return {} end
  local function selected(kind, color, name, detail)
    return ui.item_summary(icons and ui.icon(kind) or "", color, name, detail, w)
  end
  if item.more then return selected("history", "accent", "Load more") end
  if item.children then return selected("folder", "accent", item.label, "group") end
  if tab == "log" then
    return selected("commit", "warning", item.hash:sub(1, 8), item.author)
  elseif tab == "worktrees" then
    return selected("folder", "accent", item.path:match("([^/]+)/*$") or item.path,
      item.bare and "bare" or item.commit_label or "No commits yet")
  elseif tab == "branches" then
    return selected("branch", "accent", item.name, item.hash:sub(1, 8))
  end
  local state = hosted:status(item.state)
  return selected(item.kind, state[2], hosted:tag(item), state[1])
end

local function layout_summary(page, tab, view, w, h)
  local source = page.source
  summary.hidden = h < 3 or (source and not source.ready)
    -- Nothing was counted before the first answer.
    or (not source and view.refs_query and not view.loaded)
    or (not source and tab == "hosted" and not hosted.data)
  if summary.hidden then return end
  local metrics, item
  if source then
    local count = #source.results.items - (source.cursor and 1 or 0)
    metrics = { { icon = "search", style = "accent", value = count .. (source.cursor and "+" or ""),
      label = count == 1 and not source.cursor and "match" or "matches", short = "hits" } }
    item = source:current()
  else
    metrics, item = git_metrics(tab, view), view:current()
  end
  summary:set(w, h, ui.metric_spans(metrics, w, icons), git_selection(tab, item, w))
end

-- The log, branches and worktrees as Git printed them. Every view builds its own
-- rows from that, so none changes what another one shows.
local function refs_key(...) return { "files", "refs", ssh_host or false, repo.root, ... } end

local function observe_refs(view)
  app:observe("files.refs", view:refs_query(), function(answer, result)
    view.failed = result.error
    if result.error then notice(result.error) end
    if answer and answer ~= view.answer then
      view.answer = answer
      view:show(answer)
      view.loaded = true
    end
  end)
end

-- A log this long takes a while to read again, so only Ctrl+R does.
local long_log = 1000

-- Another branch was checked out. A long log waits for Ctrl+R.
function refs_moved()
  local cache = ui.queries(app.host)
  cache:invalidate(refs_key("branches"))
  cache:invalidate(refs_key("worktrees"))
  if not pages.log or pages.log.limit <= long_log then cache:invalidate(refs_key("log")) end
end

-- What a list says beside its name while its rows are old.
local function refs_label(view)
  if not view.loaded then return view.label end
  if view.failed then return "Not up to date" + G.sep + view.failed + G.sep + "Ctrl+R" end
  if (view.limit or 0) > long_log and view.answer.head ~= repo.head then return "Another branch now" + G.sep + "Ctrl+R" end
  return view.label
end

local function merged_option(view, tab)
  local option = ui.checkbox{ label = tab == "log" and "Merge commits" or "Show merged",
    footer_short = tab == "log" and "Merges" or "Merged", shortcut = tab == "log" and "F7" or "Ctrl+M",
    action = "toggle_merged", checked = true, on_change = function()
      observe_refs(view)
      if app.source and app.source.view == view then app.source:schedule() end
    end }
  view.merged, view.tab_options = prefs:bind(option, tab .. "_merged"), { option }
end

local function log_parents(view)
  return view.merged.checked and "--no-max-parents" or "--no-merges"
end

-- The number of commits is not part of the key: a longer list is the same list.
local function log_query(view)
  local root, ref, parents = repo.root, view.ref or "--all", log_parents(view)
  return { key = refs_key("log", ref, parents), retry = 0, keep = math.huge,
    stale = view.limit > long_log and math.huge or 30, fetch = function(exec, context)
      local limit = math.max(view.limit, context.data and context.data.limit or 0)
      local result, err = git_read(20, root, "log", "--graph", "--topo-order", "--no-color", "--decorate=short",
        log_format, parents, "-n", tostring(limit + 1), ref, "--")(exec)
      if not result or not result.ok then
        return nil, err or (result and (result.stderr or ""):match("[^\r\n]+")) or "Cannot read Git log"
      end
      return { raw = result.stdout, limit = limit, head = repo.head }
    end }
end

-- Read the list again with 100 more commits. The rows stay until it is there.
local function more(view)
  local last = view.items[#view.items]
  if not last or not last.more then return end
  local state = ui.observed(app, "files.refs")
  if state and state.fetching and view.limit > view.shown then return end
  view.limit = view.shown + 100
  observe_refs(view)
  -- A refresh that began with fewer commits must not answer for the longer list.
  ui.queries(app.host):invalidate(view:refs_query().key)
end

local function new_log_view(ref, label, limit)
  local view
  view = ui.records{
    ref = ref, label = label or "All refs", limit = limit or 100, shown = 0, refs_query = log_query,
    empty = function(self)
      if self.failed and #self.items == 0 then return "Cannot read Git log" end
      if not self.loaded then return "Loading…" end
      if self.query == "" then return "No commits yet" end
    end,
    search_text = function(item) return item.search or "" end,
    render = function(item, w, selected, height, flat) return commit_rows(item, w, selected, flat or view.query ~= "", height) end,
    on_open = function(self, item)
      if item.more then more(self) else return open_commit(item) end
    end,
  }
  function view:show(answer)
    local selected = self:current()
    local first_new = selected and selected.more and answer.limit > self.shown and #self.items
    self.limit, self.shown = math.max(self.limit, answer.limit), answer.limit
    self:set_items(parse_log(answer.raw, answer.limit))
    if first_new and self.query == "" then self:select(math.min(first_new, #self.items)) end
  end
  merged_option(view, "log")
  view.source_search = {
    title = "Commit messages" + G.sep + view.label, placeholder = "Search", more_label = "More matches",
    copy = function(item) return item.id end,
    open = function(item) return view:on_open(item) end,
    scope = function() return { repo and repo.root or "", view.ref or "--all", log_parents(view) } end,
    fetch = function(exec, query, cursor)
      local result, err = git_read(20, repo.root, "log", "--topo-order", "--decorate=short", log_format,
        "--fixed-strings", "--regexp-ignore-case", "--grep=" .. query, "--skip=" .. (cursor or 0),
        log_parents(view), "-n", "101", view.ref or "--all", "--")(exec)
      if not result or not result.ok then return nil, err or result.stderr end
      local items = parse_log(result.stdout, 100)
      local last = items[#items]
      if last and last.more then table.remove(items) end
      return { items = items, next = last and last.more and (cursor or 0) + 100 or nil }
    end,
  }
  return view
end

if rex.args.log_ref then
  repo = { root = assert(rex.args.path) }
  local view = new_log_view(rex.args.log_ref, rex.args.log_label)
  lookup.asked = true
  local function show_provider_of_log(answer, result)
    lookup.failed = not answer and result.error or nil
    if not answer then return end
    hosted.head = answer.head
    if same_project(answer.project, hosted.project or false) then return end
    hosted:cancel()
    hosted.project = answer.project or nil
    hosted:activity()
  end
  local heading = ui.status{ icons = icons, segments = function()
    return { { text = "Git Log", icon = icon("git") }, { text = refs_label(view), tail = true },
      lookup.failed and { text = "Provider unavailable" } or nil }
  end }
  app = ui.app{
    compact_max = compact_max, navigation_hints = false,
    footer_order = git_footer, option_strip = ui.option_strip(view.tab_options),
    body = ui.column{ heading, view, summary }, focus = view, keys = keys, icons = icons,
    search = view, counter = false,
    on_layout = function(self, w, h) layout_summary(self, "log", view, w, h - 1) end,
    on_details = function(_, item) if not item.more then view:on_open(item) end end,
    before_frame = say_lookup, on_tick = expire_notice, on_refresh = function()
      lookup.asked = true
      if hosted then hosted:retry() end
    end,
    hints = function()
      local item = view:current()
      local list = { { tostring(G.key_enter), item and item.more and "100 older" or "Open", "success", action = "open" }, ui.move_hint,
        { G.key_ctrl + "L", "100 older", "accent", action = "more" }, ui.refresh_hint, ui.close_hint }
      if related_sha("log", item) then table.insert(list, 2, { G.key_ctrl + "O", "Related " .. G.arrow_down, "info", action = "web" }) end
      return list
    end,
    selection_value = function()
      local item = view:current()
      if item and not item.more then return item.id end
    end,
    shortcuts = { title = "Git Log", { "Enter", "Open commit details" },
      { "F7", "Merge commits across logs", short = "Merge commits" },
      { "Ctrl+L", "Load 100 older commits", short = "100 older" }, { "Ctrl+Y", "Copy the commit ID" },
      { "Ctrl+R", "Refresh the log" }, { "Esc", "Close Git Log" } },
    on_key = function(_, key)
      if key == "more" then more(view)
      elseif key == "web" and hosted and hosted.project then open_related(activity_for("log", view:current()))
      elseif key == "web" and lookup.failed then notice("Provider unavailable" + G.sep + lookup.failed, "warning")
      elseif key == "yank" then
        local item = view:current()
        if item and not item.more then copy(item.id) end
      else return false end
      return true
    end,
  }
  hosted = new_host()
  if hosted then app:observe("files.provider", head_provider_query(repo.root), show_provider_of_log) end
  observe_refs(view)
  return app:run{ id = "git-log-view", app = "rex-git-log" }
end

local function tree_entries(entries)
  for _, entry in ipairs(entries) do
    entry.file, entry.symlink = not entry.is_dir, entry.kind == "link"
  end
  return entries
end
-- The folders of an SSH host. Without it the view asks Rex for this machine's.
local function ssh_listing()
  local start = rex.args.path
  return { key = { "files", "folders", ssh_host }, recover = function(err)
    return not ui.host.sign_in_failed(err) and 2 or nil
  end, fetch = function(exec, path)
    path = path ~= "" and path or start
    local entries, err, resolved = fs.list(location(path), exec)
    if not entries then return nil, err end
    return { status = "ok", path = resolved and resolved.path or path, entries = tree_entries(entries) }
  end }
end
if manager then
  files = panel.list
  function files:directory() return panel.loc.path end
  function files:display_path(path) return fs.format(location(path)) end
else
  files = assert(ui.file_view{
    source_block = assert(source_block, "Open this browser with the Rex Open Files action"),
    path = rex.args.path, icons = rex.args.icons, on_open = preview, on_edit = edit,
    show_hidden = prefs:get("hidden", true), listing = ssh_host and ssh_listing() or nil, host = rex,
    context = function()
      if repo and not ui.compact() then return { text = repo.head .. (repo.detached and " (detached)" or ""), icon = branch_icon } end
    end,
  })
  if ssh_host then
    function files:display_path(path) return fs.format(location(path)) end
  end
  files.badge = function(entry) return badges[entry.path] or (repo and " ") end
  files.footer_order = module("commander").footer_order(ui)
  files.tab_options = { prefs:bind(ui.checkbox{ label = "Show hidden files", footer_short = "Hidden", shortcut = "Ctrl+H",
    action = "hidden", checked = files.show_hidden, on_change = function(_, checked)
      files:set_show_hidden(checked)
      if app.source then app.source:schedule() end
    end }) }

  files.source_search = {
    hints = { view_hint },
    on_key = function(source, key)
      if key ~= "preview" then return false end
      local item = source:current()
      if item and item.file then preview(files, item) end
      return true
    end,
    open_label = function(item) return item.file and "View file" or "Open folder here" end,
    title = "Find paths", placeholder = "Search",
    -- What was found in one folder is of no use in another.
    scope = function() return { ssh_host or "", files:directory() or "", files.show_hidden and true or false } end,
    moved = "Files shows another folder now",
    fetch = function(exec, query, cursor)
      -- The Files backend searches where the files are, here or over SSH.
      local folder = files:directory()
      local args = { "find", folder, query, tostring(cursor or 0) }
      if not files.show_hidden then args[#args + 1] = "--hide-hidden" end
      local find = require("dot.backend").request(files_backend(folder), "files", args, { timeout = 30 })
      return ui.search_json(exec, find, nil, rex)
    end,
    copy = function(item) return ssh_host and fs.format(location(item.path)) or item.path end,
    open = function(item)
      if item.file then return preview(files, item) end
      if files:visit(item.path) then app:end_source() end
    end,
  }
end

local worktree_pane = rex.args.worktree or rex.args.source_block == nil
local tab_items = {
  { id = "files", label = "&Files", icon = icon("folder_open") },
  -- Commander already uses Alt+L to create a symlink.
  { id = "log", label = manager and "Git L&og" or "Git &Log", short = "Log", icon = commit_icon },
  { id = "branches", label = "&Branches", short = "Br", icon = branch_icon },
}
if worktree_pane and not ssh_host then
  -- This viewer starts directly in the worktree, without a shell prompt to report its cwd.
  local path = files:directory():gsub("[^/%w._~-]", function(byte) return ("%%%02X"):format(byte:byte()) end)
  io.write("\27]7;file://" .. path .. "\27\\")
  io.flush()
elseif not worktree_pane then
  table.insert(tab_items, 3, { id = "worktrees", label = "Work&trees", short = "Trees", icon = icon("worktree") })
end
local tabs = ui.tabs{ compact = ui.compact, icons = icons, items = tab_items }
function tabs_index() return tabs.index end
local hosted_index = #tab_items + 1

local function log_view()
  return new_log_view()
end

local function worktree_rows(t, w, selected)
  -- Lead with the worktree's folder name; its parent follows, muted and
  -- shortened to ~ locally, so the part that tells worktrees apart stays.
  local name = t.path:match("([^/]+)/*$") or t.path
  local parent = t.path:match("^(.*)/[^/]+/*$") or ""
  local home = not ssh_host and os.getenv("HOME")
  if home and home ~= "" and (parent == home or parent:sub(1, #home + 1) == home .. "/") then
    parent = "~" .. parent:sub(#home + 1)
  end
  if parent == "" then parent = "/" end
  local path = name .. "  " .. parent
  local branch = t.branch and t.branch:gsub("^refs/heads/", "") or (t.bare and "Bare" or "Detached")
  local hash = t.commit_label or "No commits yet"
  if ui.compact() then
    local mark = (t.current and " " .. G.check or "") .. (t.prunable and " !" or t.locked and " " .. G.lock or "")
    if not t.branch and not t.bare and t.HEAD then branch = t.HEAD:sub(1, 8) end
    local room = w - ui.width(mark) - ui.width(branch_icon) - 2
    local tail = (t.bare or not t.branch) and "" or (" " .. commit_icon .. " " .. hash)
    if ui.width(name) + ui.width(branch) + ui.width(tail) > room then tail = "" end
    room = room - ui.width(tail)
    local first = ui.fit_head(name, math.max(1, room - math.min(math.floor(room / 2), ui.width(branch))))
    return { { { first, selected and "selected" or "title" },
      { " " .. branch_icon .. " " .. ui.fit_tail(branch, room - ui.width(first)), "accent" },
      { tail, "warning" }, { mark, t.prunable and "danger" or t.locked and "warning" or "success" } } }
  end
  local row = {}
  local rows = { row }
  local function field(glyph, value, style, value_style)
    local size = ui.width(glyph) + 1 + ui.width(value)
    if #row > 0 then
      if ui.measure(row) + 2 + size <= w then
        row[#row + 1] = "  "
      else
        row = {}
        rows[#rows + 1] = row
      end
    end
    row[#row + 1] = { glyph .. " ", style }
    row[#row + 1] = { value, value_style or style }
  end
  -- Budget for the hash first. On tiny panes wrap whole fields in reading order.
  local room = w - 6 - (t.bare and 0 or 4 + ui.width(hash)) - (t.current and 2 or 0)
  local branch_width = math.min(ui.width(branch), math.max(6, math.floor(room / 2), room - ui.width(path)))
  local path_width = room - branch_width
  if path_width < math.min(7, ui.width(path)) then
    path_width, branch_width = w - 2, w - 2
  end
  local shown = ui.fit_head(name, path_width)
  field(folder_icon, shown, "warning", selected and "selected" or "title")
  local spare = path_width - ui.width(shown) - 2
  if spare >= 4 then row[#row + 1] = { "  " .. ui.fit_tail(parent, spare), "muted" } end
  field(branch_icon, ui.fit_tail(branch, branch_width), "accent")
  if not t.bare then field(commit_icon, hash, "warning") end
  if t.current then row[#row + 1] = { " " .. G.check, "success" } end
  local fields = #rows
  if t.main and not t.current then rows[#rows + 1] = { { "Primary worktree", "muted" } } end
  local marks = hosted and hosted:badges(t.HEAD, t.host_branch)
  if marks and #marks > 0 then rows[#rows + 1] = marks end
  for _, flag in ipairs({ { t.locked, "Locked", "warning" }, { t.prunable, "Prunable", "danger" } }) do
    local reason, label, style = flag[1], flag[2], flag[3]
    if reason then
      rows[#rows + 1] = { { label, style }, { reason ~= "" and " " .. G.sep + reason or "", "text" } }
    end
  end
  -- Detail rows line up with the folder name, as branch rows do under theirs.
  for i = fields + 1, #rows do table.insert(rows[i], 1, "  ") end
  return rows
end

local function open_worktree_log(t)
  if not t.HEAD then return notice("This worktree has no commit to show", "info") end
  -- Use the shared repository so a missing worktree folder can still show its commit.
  open_log(t.HEAD, t.commit_label)
end

-- Only ask Git for reachability when hiding merged branches. Keep HEAD
-- visible for orientation and keep detached worktrees, which have no branch.
local function read_merged(exec, root)
  return run_git(exec, root, "for-each-ref", "--merged=HEAD", "--format=%(refname)", "refs/heads", "refs/remotes")
end

local function merged_refs(answer)
  local merged = {}
  for ref in (answer.merged or ""):gmatch("[^\n]+") do merged[ref] = true end
  return merged
end

local function worktrees_query(view)
  local root, all = repo.root, view.merged.checked
  return { key = refs_key("worktrees", all), stale = 30, retry = 0, fetch = function(exec)
    local answer, err = { root = root }
    answer.raw, err = run_git(exec, root, "worktree", "list", "--porcelain", "-z")
    if not answer.raw then return nil, err end
    answer.upstreams, err = run_git(exec, root, "for-each-ref", "--format=%(refname)%00%(upstream:short)", "refs/heads")
    if not answer.upstreams then return nil, err end
    if not all then
      answer.merged, err = read_merged(exec, root)
      if not answer.merged then return nil, err end
    end
    return answer
  end }
end

local function parse_worktrees(answer)
  local items, item, head = {}, nil, nil
  for field in answer.raw:gmatch("([^%z]+)%z") do
    local key, value = field:match("^(%S+) ?(.*)$")
    if key == "worktree" then
      item = { id = value, path = value, current = value == answer.root, main = #items == 0 }
      items[#items + 1] = item
    elseif item and key == "HEAD" then
      if not value:match("^0+$") then item.HEAD = value end
      if item.current then head = item.HEAD end
    elseif item then
      item[key] = value
    end
  end
  local upstreams = {}
  for ref, upstream in answer.upstreams:gmatch("([^%z\n]+)%z([^\n]*)\n") do upstreams[ref] = hosted_branch(upstream) end
  local merged, visible = merged_refs(answer), {}
  for _, tree in ipairs(items) do
    if tree.HEAD then tree.commit_label = tree.HEAD == head and "HEAD" or tree.HEAD:sub(1, 8) end
    tree.host_branch = upstreams[tree.branch]
    if tree.current or not merged[tree.branch] then visible[#visible + 1] = tree end
  end
  return visible
end

local function worktree_view()
  local view = ui.records{
    items = {}, refs_query = worktrees_query,
    empty = function(self) return self.failed or self.loaded and "No worktrees" or "Loading…" end,
    search_text = function(t)
      return table.concat({ t.path, files:display_path(t.path), t.branch or "", t.HEAD or "", t.commit_label or "" }, " ")
    end,
    render = worktree_rows,
    on_open = function(_, t)
      local host = ssh_host
      -- Git lists a worktree also when its folder is gone.
      app:effect("worktree", function(exec)
        local found, err = ask_git(exec, t.path, "rev-parse", "--show-toplevel", "--is-inside-work-tree")
        if ssh_host ~= host then return end
        if not found then
          local gone = not err or err:find("cannot change to", 1, true)
          return notice("Cannot open worktree: " .. (gone and "No folder at " .. ui.display(t.path) or err))
        end
        local name = t.path:match("([^/]+)/*$") or t.path
        local ref = t.branch and t.branch:gsub("^refs/heads/", "") or (t.HEAD and t.HEAD:sub(1, 8))
        local title = ui.pane_title(G.tree + "Worktree", ui.fit_head(ui.display(name), 29), ref, ssh_host)
        open_viewer(title, { path = t.path, worktree = true })
      end)
      return true
    end,
  }
  function view:open_details(t)
    local fields = {
      { icon = branch_icon, label = "Branch", value = t.branch and t.branch:gsub("^refs/heads/", "")
        or (t.bare and "Bare" or "Detached") },
    }
    if not t.bare then
      fields[#fields + 1] = { icon = commit_icon, label = "Commit", value = t.HEAD or "No commits yet" }
    end
    for _, flag in ipairs({ { t.locked, "Locked" }, { t.prunable, "Prunable" } }) do
      if flag[1] then fields[#fields + 1] = { label = flag[2], value = flag[1] ~= "" and flag[1] or "Yes" } end
    end
    return open_viewer(ui.pane_title(G.tree + "Worktree", t.path:match("[^/]+$") or t.path, ssh_host),
      { file_detail = "info", location = location(t.path), worktree_fields = fields })
  end
  function view:show(answer)
    self:set_items(parse_worktrees(answer))
    if not self.loaded then self:select_id(answer.root) end
  end
  merged_option(view, "worktrees")
  view.source_search = {
    title = "Git worktrees", placeholder = "Search", open_label = function() return "Open files" end,
    copy = function(t) return ssh_host and fs.format(location(t.path)) or t.path end,
    open = function(t) return view:on_open(t) end,
    scope = function() return { repo and repo.root or "", view.merged.checked } end,
    fetch = function(exec, query)
      local answer, err = view:refs_query().fetch(exec)
      return answer and { items = ui.match_items(parse_worktrees(answer), query, view.search_text) }, err
    end,
  }
  return view
end

local function branches_query(view)
  local root, all = repo.root, view.merged.checked
  return { key = refs_key("branches", all), stale = 30, retry = 0, fetch = function(exec)
    local answer, err = {}
    answer.raw, err = run_git(exec, root, "for-each-ref", "--sort=refname",
      "--format=%(refname)%00%(objectname)%00%(HEAD)%00%(upstream:short)%00%(upstream:track,nobracket)%00%(subject)%00%(symref)",
      "refs/heads", "refs/remotes")
    if not answer.raw then return nil, err end
    if not all then
      answer.merged, err = read_merged(exec, root)
      if not answer.merged then return nil, err end
    end
    return answer
  end }
end

local function parse_branches(answer)
  local roots, folders, branches, current = {}, {}, {}, nil
  local function group(parent, name)
    local id = (parent and parent.id or "") .. "/" .. name
    if not folders[id] then
      local children = parent and parent.children or roots
      folders[id] = { id = id, label = name, icon = folder_icon, children = {} }
      children[#children + 1] = folders[id]
    end
    return folders[id]
  end
  local merged = merged_refs(answer)
  for line in answer.raw:gmatch("[^\n]+") do
    local ref, hash, head, upstream, tracking, subject =
      line:match("^([^%z]+)%z(%x+)%z(.)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z$")
    if ref and (head == "*" or not merged[ref]) then
      local kind, name = ref:match("^refs/([^/]+)/(.+)$")
      local parent = group(nil, kind == "heads" and "Local" or "Remotes")
      for prefix in name:gmatch("([^/]+)/") do parent = group(parent, prefix) end
      if head == "*" then current = ref end
      local branch = {
        id = ref, name = name, label = name:match("[^/]+$"), hash = hash, current = head == "*",
        upstream = upstream, tracking = tracking, subject = subject,
        host_branch = hosted_branch(kind == "remotes" and name or upstream),
      }
      parent.children[#parent.children + 1] = branch
      branches[#branches + 1] = branch
    end
  end
  return branches, roots, current
end

local function branch_view()
  local function branch_rows(b, selected, flat)
    local rows = {
      { { b.current and G.check:pad() or branch_icon .. " ", b.current and "success" or "accent" },
        { flat and b.name or b.label, b.current and "success" or selected and "selected" or "title" },
        { "  " .. b.tracking, "warning" } },
    }
    if ui.compact() then return rows end
    rows[2] = { { "  " .. b.hash:sub(1, 8) .. "  ", "warning" }, { b.subject, "muted" } }
    if b.upstream ~= "" then rows[3] = { { "  " .. G.arrow_right + b.upstream, "info" } } end
    if hosted and hosted.project then
      local marks = hosted:badges(b.hash, b.host_branch, b.subject)
      if #marks > 0 then
        table.insert(marks, 1, "  ")
        rows[#rows + 1] = marks
      end
    end
    return rows
  end
  local view
  view = ui.tree{
    roots = {}, locals = 0, remotes = 0, refs_query = branches_query,
    empty = function(self) return self.failed or self.loaded and "No branches yet" or "Loading…" end,
    search_text = function(b) return table.concat({ b.name, b.hash, b.upstream, b.subject }, " ") end,
    render = function(b, _, selected, height, flat) return branch_rows(b, selected, flat or view.query ~= "") end,
    on_open = function(_, b) open_log(b.id, b.name) end,
  }
  function view:show(answer)
    local branches, roots, current = parse_branches(answer)
    local remotes = 0
    for _, branch in ipairs(branches) do
      if branch.id:match("^refs/remotes/") then remotes = remotes + 1 end
    end
    self.label = #branches .. (#branches == 1 and " branch" or " branches")
    self.locals, self.remotes = #branches - remotes, remotes
    self:set_roots(roots)
    if not self.loaded and current then self:select_id(current) end
  end
  merged_option(view, "branches")
  view.source_search = {
    title = "Git branches", placeholder = "Search", open_label = function() return "View log" end,
    label = function(b) return b.name end,
    open = function(b) return open_log(b.id, b.name) end,
    scope = function() return { repo and repo.root or "", view.merged.checked } end,
    fetch = function(exec, query)
      local answer, err = view:refs_query().fetch(exec)
      return answer and { items = ui.match_items((parse_branches(answer)), query, view.search_text) }, err
    end,
  }
  return view
end

-- Keep the meaning of reused keys specific to the visible tab.
local function git_shortcuts(tab)
  local rows = {
    { section = "Git" },
    { "Tab", "Next view" }, { "Shift+Tab", "Previous view" },
    { "Enter", "Open selection", alias = tab == "branches" and "Ctrl+D / Double-click" or "Double-click" },
    { "Ctrl+Y", "Copy selection" }, { "Ctrl+R", "Refresh tab" },
    { "Ctrl+G", "Return to Files" }, { "Esc", "Close" },
  }
  if tab ~= "branches" then rows[#rows + 1] = { "Ctrl+D", "Open details in a pane" } end
  if tab == "log" then
    rows[#rows + 1] = { "Ctrl+L", "Load 100 older commits", short = "100 older" }
    rows[#rows + 1] = { "F7", "Merge commits across logs", short = "Merge commits" }
  elseif tab == "hosted" then
    rows[#rows + 1] = { G.arrow_left + G.arrow_right, "Toggle activity groups", short = "Fold / expand" }
    rows[#rows + 1] = { "Ctrl+M", "Include merged reviews", alias = "F7" }
    rows[#rows + 1] = { "Ctrl+A", "Hide closed reviews", alias = "F8" }
  else
    rows[#rows + 1] = { "Ctrl+M", "Include branches merged into HEAD", alias = "F7" }
    if tab == "worktrees" then rows[#rows + 1] = { "Ctrl+L", "Open worktree log" }
    else rows[#rows + 1] = { G.arrow_left + G.arrow_right, "Toggle branch groups", short = "Fold / expand" } end
  end
  if hosted and hosted.project then
    rows[#rows + 1] = { "Ctrl+O", tab == "hosted" and "Open in browser" or "Open related activity" }
  end
  return rows
end

local header = ui.status{
  icons = icons,
  segments = function(_, w)
    local mark = lookup.failed and { text = "Provider unavailable" } or nil
    if active == "worktrees" then
      local view = pages.worktrees
      if view.failed and view.loaded then return { { text = refs_label(view), tail = true }, mark } end
      return { mark }
    end
    if active == "hosted" then
      local state = hosted.failed and hosted.data and "Not up to date" + G.sep + hosted.failed
      return { { text = hosted.project.path, tail = true },
        { text = state or app.source and "All activity" or "Reviews" + G.sep + "30 per page" } }
    end
    if active == "branches" then
      return { { text = repo.head, icon = branch_icon }, { text = refs_label(pages.branches) }, mark }
    end
    local list = { { text = repo.head .. (repo.detached and " (detached)" or ""), icon = branch_icon },
      { text = refs_label(pages.log), tail = true },
      { text = files:display_path(repo.root), icon = folder_icon, tail = true } }
    if ui.compact() then list[3] = mark elseif mark then table.insert(list, 3, mark) end
    -- Lead with the shared route badge (Local, SSH → host, Rex → host) when it fits.
    local place = ui.host and (ssh_host and ui.host.remote_place(ssh_host) or ui.host.here())
    local badge = place and ui.host.segment(place, w, icons)
    if badge then table.insert(list, 1, badge) end
    return list
  end,
}

local function hosted_view()
  local view = hosted:overview(open_hosted)
  local function checkbox(state, label, shortcut, action)
    -- Preserve the existing inclusion preferences. Active excludes closed reviews.
    local key = "hosted_" .. state
    local inverted = state == "closed"
    local included = prefs:get(key, true)
    if not included then view:show_review_state(state, false) end
    return ui.checkbox{ label = "Show " .. label:lower(), footer_short = label, shortcut = shortcut,
      action = action, checked = included ~= inverted, on_change = function(_, checked)
      prefs:set(key, checked ~= inverted)
      view:show_review_state(state, checked ~= inverted)
      if app.source and app.source.view == view then app.source:schedule() end
      app.focus = view
    end }
  end
  view.tab_options = { checkbox("merged", "Merged", "Ctrl+M", "toggle_merged"),
    checkbox("closed", "Active", "Ctrl+A", "toggle_active") }
  return view
end
local factories = { log = log_view, worktrees = worktree_view, branches = branch_view, hosted = hosted_view }

-- Only explicit requests open a reader. The list keeps its selection and
-- scroll position, including when the request came from source search.
local function open_details(_, item)
  if item.more or item.kind == "notice" then return notice("Select an item first", "info") end
  if active == "files" then
    return open_viewer(ui.pane_title(G.clipboard + "Properties", item.name, ssh_host),
      { file_detail = "info", location = location(item.path) })
  elseif active == "worktrees" then
    return pages.worktrees:open_details(item)
  elseif active == "hosted" then
    if item.kind == "group" then
      return open_hosted{ kind = "group", section = item.id, title = item.label, url = item.url }
    end
    return open_hosted(item)
  end
  return pages.log:on_open(item)
end

local switch_shortcut = manager and #manager.shortcuts + 1
function update_tabs()
  local provider = hosted and hosted.project and hosted.project.provider
  tab_items[hosted_index] = provider and { id = "hosted", label = "&" .. provider, icon = icon(provider == "GitHub" and "github" or "gitlab") } or nil
  tabs.items = manager and not repo and { tab_items[1] } or tab_items
  if manager then
    manager.shortcuts[switch_shortcut] = #tabs.items > 1 and { "Tab / Shift+Tab", "Switch views" } or nil
  end
  return provider
end
local function file_counter() return files:counter() end
function switch(index)
  local provider = update_tabs()
  tabs.index = (repo or manager) and tabs.items[index] and index or 1
  local next_tab = tabs:current().id
  if active ~= next_tab then
    app:cancel_read()
    app:end_source()
    if manager then
      manager:end_source()
      if active == "files" then panel.cover() end
    end
    if hosted then hosted:cancel() end
    app:unobserve("files.refs")
    app.pulse_start = nil
  end
  active = next_tab
  observe_facts()
  if manager and active == "files" then
    tabs.options = nil
    return
  end
  if active ~= "files" and not pages[active] then pages[active] = factories[active]() end
  local view = pages[active] or files
  -- The tab is painted before its first read starts.
  if view.refs_query then observe_refs(view) end
  if active == "hosted" then view:refresh(false)
  elseif active ~= "files" and provider then hosted:activity() end
  app.focus = view
  local browsing = active == "files"
  app.footer_order = browsing and files.footer_order or git_footer
  -- Branches has one open action for both keys, including in search results.
  app.on_details = active ~= "branches" and open_details or nil
  keys["\4"] = active == "branches" and "open" or nil
  keys["[100;5u"] = keys["\4"]
  -- Rex reports Ctrl+M separately from the carriage return sent by Enter.
  keys["[109;5u"] = (active == "branches" or active == "worktrees" or active == "hosted") and "toggle_merged" or nil
  keys["\1"] = active == "hosted" and "toggle_active" or "first"
  keys["[97;5u"] = keys["\1"]
  app.filter_select_all = active ~= "hosted"
  app.copy_label = browsing and "Copy path" or nil
  keys["\7"] = browsing and "info" or "source"
  keys["[103;5u"] = keys["\7"]
  keys.F3 = browsing and "preview" or nil
  keys["\8"], keys["[104;5u"] = browsing and "hidden" or nil, browsing and "hidden" or nil
  tabs.options = view.tab_options
  app.body = not manager and not repo and files or browsing and ui.column{ tabs, files } or ui.column{ tabs, header, view, summary }
  app.counter = browsing and file_counter or false
  app.shortcuts = browsing and shortcuts or git_shortcuts(active)
end
tabs.on_change = function(_, _, index) switch(index) end

-- Ctrl+R also asks Git and the provider again, as it does for every query here.
-- When the repository turns out to be another one, show_repo starts its tab anew.
local function refresh()
  if opening then return end
  lookup.asked = true
  local view = pages[active]
  if active == "files" then files:refresh()
  elseif active == "hosted" then view:refresh(true) end
end

local function hints()
  if opening then return { ui.close_hint } end
  if active == "files" then
    local result = (manager or repo) and { ui.views_hint } or {}
    local item = files:current()
    if item then
      result[#result + 1] = { tostring(G.key_enter), "Open", "success", action = "open" }
      result[#result + 1] = view_hint
      result[#result + 1] = move_hint
      result[#result + 1] = edit_hint
      result[#result + 1] = tree_hint
    end
    result[#result + 1] = { tostring(G.key_backspace), "Up", "warning" }
    result[#result + 1] = { G.key_ctrl + "G", "Properties", short = "Info", action = "info" }
    result[#result + 1] = ui.refresh_hint
    result[#result + 1] = ui.close_hint
    return result
  end
  local item = pages[active]:current()
  local action = item and item.more and (active == "log" and "100 older" or "Load more") or "Open"
  if item and active == "worktrees" then action = "Open files" end
  if item and active == "branches" and not item.children then action = "View log" end
  if item and item.children then
    local tree = pages[active]
    action = tree.query == "" and tree:is_expanded(item) and "Collapse" or "Expand"
  end
  if active == "hosted" and item and item.kind == "run" then
    action = "Open run"
  end
  local list = { ui.views_hint, ui.move_hint,
    ui.refresh_hint, ui.close_hint }
  if item and item.kind ~= "notice" then table.insert(list, 2, { tostring(G.key_enter), action, "success", action = "open" }) end
  if active == "hosted" and item and item.url and item.url ~= "" then table.insert(list, 2, { G.key_ctrl + "O", "Web " .. G.arrow_ne, "info", action = "web" })
  elseif related_sha(active, item) then table.insert(list, 2, { G.key_ctrl + "O", "Related " .. G.arrow_down, "info", action = "web" }) end
  if active == "worktrees" and item and item.HEAD then table.insert(list, 2, { G.key_ctrl + "L", "View HEAD log", "warning", action = "more" })
  elseif active == "log" then table.insert(list, 2, { G.key_ctrl + "L", "100 older", "accent", action = "more" }) end
  return list
end

app = ui.app{
  compact_max = compact_max, navigation_hints = false,
  body = files, keys = keys, shortcuts = shortcuts, hints = hints, icons = icons, option_strip = tabs,
  actions = function()
    if active == "files" and not manager then
      return { { label = "Return to source", action = "source", section = "Navigate" } }
    end
    if active == "files" then return end
    local node = pages[active]:current()
    local entries = { { label = "Return to Files", key = "Ctrl+G", action = "source", section = "Navigate" } }
    if active == "branches" and node and not node.children then
      entries[#entries + 1] = { label = "View log" + G.sep + tostring(node.id), key = "Enter", action = "open", section = "Branch" }
    end
    return entries
  end,
  search = function() return pages[active] or files end,
  on_details = open_details,
  selection_value = function()
    local item = (pages[active] or files):current()
    if not item or item.more then return end
    if active == "log" then return item.id end
    if active == "branches" then return item.name or item.label end
    if active == "hosted" then return item.url end
    return ssh_host and item.path and fs.format(location(item.path)) or item.path
  end,
  counter = file_counter,
  message = function() return active == "files" and files.message or nil end,
  on_tick = expire_notice, on_refresh = refresh,
  before_frame = function(self)
    if not manager then follow_folder() end
    say_lookup(self)
  end,
  on_layout = function(self, w, height)
    tabs.hidden = height <= 2
    tabs.height = height >= 4 and 2 or 1
    -- Worktrees need no heading, except to say that the list is old. The mark of the
    -- provider alone is not worth a row of a short pane.
    header.hidden = height <= 4 or active == "worktrees" and (#header.segments(header, w) == 0
      or height < 16 and not pages.worktrees.failed)
    if active ~= "files" then
      local available = height - (tabs.hidden and 0 or tabs.height) - (header.hidden and 0 or 1)
      layout_summary(self, active, pages[active], w, available)
    end
  end,
  on_key = function(_, key, value, x)
    if key == "idle" then return false end
    if opening then return key ~= "quit" end
    message = nil
    if active == "files" and key == "edit" and not (files:current() and files:current().file) then
      app:notify("Select a file to edit", "warning")
      return true
    end
    if active == "files" and key == "info" then
      local item = files:current()
      if item then open_details(app, item) end
      return true
    end
    if active == "files" and key == "preview" then
      local item = files:current()
      if item and item.file then preview(files, item) else app:notify("Select a file to view", "warning") end
      return true
    end
    if not manager and not repo then return false end
    if key == "tab" or key == "backtab" or
      (key == "click" and not tabs.hidden and value <= tabs.height) then
      tabs:handle(key, value, x)
      return true
    end
    if active == "files" then return false end
    local view = pages[active]
    local item = view:current()
    if key == "source" then
      if not manager then files:handle("source") end
      switch(1)
    elseif key == "more" and active == "log" then more(view)
    elseif key == "more" and active == "worktrees" and item then open_worktree_log(item)
    elseif key == "web" and active == "hosted" and item and item.url then
      open_web(item.url, app)
    elseif key == "web" and hosted and hosted.project and active ~= "hosted" and item then
      open_related(activity_for(active, item))
    elseif key == "web" and lookup.failed then
      notice("Provider unavailable" + G.sep + lookup.failed, "warning")
    elseif key == "yank" and active == "hosted" then
      if item then copy(item.url) end
    elseif key == "yank" and item and not item.more and not item.children then
      copy(item.url or item.name or (ssh_host and item.path and fs.format(location(item.path))) or item.path or item.id)
    else return false end
    return true
  end,
}
if not manager then switch(1) end
if manager then
  table.insert(manager.body, 1, tabs)
  local before, layout, handle = manager.before_frame, manager.on_layout, manager.on_key
  local read_folder = manager.on_refresh
  function manager:before_frame(w, h)
    follow_folder()
    before(self, w, h)
    say_lookup(self)
  end
  function manager:on_refresh(reason, exec)
    if reason == "manual" then lookup.asked = true end
    return read_folder(self, reason, exec)
  end
  function manager:on_layout(w, h)
    tabs.hidden, tabs.height = #tabs.items < 2 or h < 3, h >= 5 and 2 or 1
    layout(self, w, h - (tabs.hidden and 0 or tabs.height))
  end
  function manager:on_key(key, y, x)
    if key == "accelerator" and y == "o" and not repo then
      self:notify("Not in a Git working tree", "warning")
      return true
    elseif key == "tab" or key == "backtab" then
      return #tabs.items == 1 or tabs:handle(key, y, x)
    elseif key == "click" and not tabs.hidden and y <= tabs.height then
      return tabs:handle(key, y, x)
    end
    return handle(self, key, y, x)
  end
  panel.badge = function(entry) return badges[entry.path] end
  panel.branch = function() return repo and repo.head end
  -- Follow the work pane onto another machine. Re-root only while the pane
  -- still shows the place it last followed; a folder the user chose stays.
  local work_block = rex.args.work_block
  if not worktree_pane and work_block and ui.host and ui.host.follow and fs.locate then
    panel.home = not panel.loc.host and panel.loc or ui.reload_state and ui.reload_state.home
    panel.following = not ui.reload_state or ui.reload_state.following or nil
    -- Each step runs in the background, and a folder chosen meanwhile wins.
    -- How to find the place that Files still has to go to.
    local missed
    local function reroot(page, find)
      missed = find
      local where
      panel.visit(function(exec)
        local place = find(exec)
        where = place
        local loc, err = fs.locate(place, exec)
        -- Right after exit the local shell may not have reported its directory
        -- yet; go back to the local folder Files last showed.
        if not loc and place and place.kind == "local" then loc = panel.home end
        return loc, err or "The work pane's folder is unknown"
      end, nil, function(ok, loc)
        missed = nil
        -- A place that could not be looked up may answer after the next move.
        if loc then panel.following = ok or nil end
        if not ok then return end
        -- Resume can run between host polls. Compare the next cd against the
        -- folder we just opened, even if it returns to the last polled path.
        ui.host.found(page, where)
        if not panel.loc.host then panel.home = panel.loc end
      end, true)
    end
    panel.resume = function()
      reroot(manager, function(exec) return ui.host.where({ exec = exec, block = rex.block }, work_block) end)
    end
    -- A cd in the work pane moves the listing too, under the same rule. While
    -- the user is on the way to a folder of their own, it waits for how that ends.
    local function follow_change(page, where, previous)
      if previous.kind == "pending" then
        -- Files opened where the pane was. Only another machine is news.
        if ui.reload_state or where.kind == "local" or where.kind == "unreachable" or panel.loc.host then return end
      end
      if not panel.following then return end
      local going = panel.going()
      local function find() return where end
      if going and not going.follow then missed = find return end
      reroot(page, find)
    end
    panel.on_stay = function()
      local find = missed
      missed = nil
      if find and panel.following then reroot(manager, find) end
    end
    ui.host.follow(manager, { block = work_block, on_change = follow_change, on_cwd = follow_change })
  end
  -- Watched changes refresh Git badges at most every five seconds.
  local watch_git_at
  panel.on_watch = function()
    local now = os.clock()
    if watch_git_at and now - watch_git_at < 5 then return end
    watch_git_at = now
    -- A poll, so an idle pane beside a busy folder stays still.
    for _, name in ipairs({ "files.repo", "files.status" }) do ui.refetch(manager, name, { quiet = true }) end
  end
  switch(1)
  follow_folder()
  if rex.args.git_log and not repo then
    opening, app.body = true, ui.loader{}
  elseif rex.args.git_log then switch(2) end
  function manager:reload_state()
    return { location = panel.loc, git = active ~= "files", following = panel.following ~= nil, home = panel.home,
      order = panel.order.label, history = panel.history, position = panel.list:save_position() }
  end
  function manager:on_exit()
    directory_watch:stop()
    if hosted then hosted:cancel() end
    app:cancel_read()
  end
  local tick = app.on_tick
  function app:on_tick(now)
    local updated = manager:on_tick(now)
    return tick(self, now) or updated
  end
  return manager:run({ id = "files-directory", app = "rex-files" }, function()
    return active == "files" and not opening and manager or app
  end)
end
app:run{ id = rex.args.tree and "tree-files-view" or worktree_pane and "worktree-files-view" or "files-view", app = "rex-files" }
