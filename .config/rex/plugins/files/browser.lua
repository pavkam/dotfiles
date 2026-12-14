local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
if rex.args.path_hex then
  rex.args.path = rex.args.path_hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)
end
local terminal = "com.superlogical.terminal"
local source_block = rex.args.source_block or (rex.args.path and rex.block_id)
local move_hint, tree_hint = ui.move_hint, ui.tree_hint
local edit_hint = { "F4", "Edit", "success" }
local root_hint = { "⌃↵", "Root", "special" }
local shortcuts = {
  title = "Files",
  { section = "Navigation" },
  { "↑ ↓", "Move selection" },
  { "←", "Collapse a folder or go to its parent" },
  { "→", "Expand a folder or enter its first child" },
  { "PgUp PgDn", "Move one page", alias = "⌘↑ ⌘↓" },
  { "Home End", "Jump to the first or last entry", alias = "⌘← ⌘→" },
  { "Ctrl+A", "Jump to the first entry" },
  { "Backspace", "Go up one directory" },
  { section = "Files and folders" },
  { "Enter", "Toggle a folder or preview a file in Leaf" },
  { "F4", "Edit the file in $EDITOR", alias = "Ctrl+E" },
  { "F7", "Show or hide dotfiles and hidden folders" },
  { "Ctrl+Enter", "Use this folder as the root" },
  { "Ctrl+G", "Go to the source terminal’s directory" },
  { "F3", "Refresh the tree" },
  { "Type", "Fuzzy-find files and folders" },
  { section = "Mouse" },
  { "Click", "Select an entry" },
  { "Double-click", "Toggle a folder or preview a file" },
  { "Wheel", "Scroll without changing the selection" },
  { section = "Pane" },
  { "Ctrl+Space → f", "Open a new Files pane" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Close Files" },
}

local keys = {
  ["\15"] = "web", ["[111;5u"] = "web",
  ["\7"] = "source", ["[103;5u"] = "source",
  ["\1"] = "first", ["[97;5u"] = "first",
  ["\5"] = "edit", ["[101;5u"] = "edit",
  ["\25"] = "yank", ["[121;5u"] = "yank",
  ["\12"] = "more", ["[108;5u"] = "more",
  F4 = "edit", F7 = "toggle_visibility", F8 = "toggle_closed",
}

local editor_launcher = [[
if [ -z "$EDITOR" ]; then
  printf '%s\n' 'Set EDITOR to edit files.' >&2
  exit 1
fi
exec sh -c 'exec '"$EDITOR"' "$1"' rex-files-editor "$1"
]]

local function split_below(anchor, directory, label, command, interactive)
  if directory and ui.display(directory) ~= directory then directory = nil end
  return rex.session.new_split{
    anchor_id = anchor, direction = "vertical", side = "after", ratio = 0.45, focus = true,
    layout = { block = {
      flavor = terminal .. ".shell", label = ui.display(label),
      options = { cwd = directory, command = command, interactive = interactive },
    } },
  }
end

local icons = rex.args.icons ~= false
local ssh_host = rex.args.ssh_host
-- Files' modules and helpers, here or in the bundle cache on another Rex host.
local function helper_dir() return ui.plugin_dir() end
local function module(name)
  return assert(loadfile(helper_dir() .. name .. ".lua"))(ui)
end
local function location(path) return { host = ssh_host, path = path } end
local function relaunch(options)
  options.icons = icons
  if options.path and ui.display(options.path) ~= options.path then
    options.path_hex = options.path:gsub(".", function(byte) return ("%02x"):format(byte:byte()) end)
    options.path = nil
  end
  -- Child panes on the same SSH host replay the work pane's ssh options.
  if options.ssh_host and fs and fs.ssh_options then options.ssh_options = fs.ssh_options[options.ssh_host] end
  -- relaunch uses its caller's source file as the local viewer path. Keep
  -- this frame even when a nested widget asks for a child pane.
  local command = ui.relaunch(options)
  return command
end
local fs, open_entry, open_directory, manager, panel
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
    open_directory = function(loc, focus, below)
      local command = directories.command(relaunch{ manager = true, path = loc.path, ssh_host = loc.host,
        source_block = rex.args.work_block or source_block })
      local spec = {
        ratio = 0.5, focus = focus ~= false,
        layout = { block = { flavor = terminal .. ".shell", label = "📁 Files", options = { command = command } } },
      }
      local result, err
      if below then
        spec.anchor_id, spec.direction, spec.side = rex.block_id, "vertical", "after"
        result, err = rex.session.new_split(spec)
      else
        result, err = ui.open_right_column(rex.block_id, spec)
      end
      return result and result.block_ids[1] or nil, err
    end
    local registry = directories.new(rex, fs, ui, open_directory)
    local start = location(assert(rex.args.path))
    if rex.args.start_from then
      local origin = registry.get(rex.args.start_from)
      if origin then
        start = origin.loc
        rex.args.work_block = origin.work_block or rex.args.work_block
      end
    end
    ssh_host = start.host
    manager, panel = module("commander").new(ui, fs, ops, {
      icons = icons, start = start, select = rex.args.select, open = open_entry, places = module("places").new(fs),
      panes = registry, transfer_ui = module("transfer_ui").new(ui, fs, icons),
      preview = module("preview").new(ui, fs, { icons = icons }),
      watch = module("watch").new(ui, fs, rex),
    })
  end
end

local function open_file_pane(view, file, label, command, interactive)
  local blocks = rex.session.list_blocks{}
  local anchor = rex.block_id
  for _, block in ipairs(blocks and blocks.blocks or {}) do
    if block.block_id == source_block and block.placement == "placed" then
      anchor = source_block
      break
    end
  end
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
  return open_file_pane(view, file, "media-file", { "leaf", "open", file })
end

local function edit(view, entry)
  if ssh_host then
    local _, err = open_entry("edit", location(entry.path), entry)
    view.message = err
    return
  end
  local file = entry.path
  -- The interactive login shell loads EDITOR from the host's shell configuration.
  open_file_pane(view, file, "Editor", { "sh", "-c", editor_launcher, "rex-files", file }, true)
end

local files

-- Keep all Git invocations on the same host and in the directory shown by Files.
-- No shell interpolation, background fetches, optional index writes or external diff tools.
local app
local function git_command(path, ...)
  local argv = { "git", "--no-pager", "--no-optional-locks", "-C", path,
    "-c", "color.ui=false", "-c", "log.showSignature=false", "-c", "core.fsmonitor=false", ... }
  return ssh_host and assert(fs.command(location(path), argv)) or argv
end

local function git(path, ...)
  if not rex.exec then return end
  local result, err = app:exec(git_command(path, ...), { timeout = 5 })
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
    "--numstat", "--shortstat", "--summary", id, "--" }
end

-- Returns sha, author, date, body, changed-file fields and summary paragraphs.
local function parse_commit(raw)
  local sha, author, date, body, stats = raw:match("^([^%z]+)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z(.*)$")
  if not sha then return end
  body = body:gsub("\r\n", "\n"):gsub("\n+$", "")
  local files, summary = {}, {}
  for line in stats:gmatch("[^\r\n]+") do
    local added, removed, path = line:match("^([%d-]+)\t([%d-]+)\t(.+)$")
    if path then
      local delta = added == "-" and { { "Binary", "muted" } }
        or { { "+" .. added, "success" }, "  ", { "−" .. removed, "danger" } }
      local glyph = ui.file_style{ file = true, name = path:match("[^/]+$") or path }
      files[#files + 1] = { icon = icons and glyph.icon or "", icon_style = glyph.color,
        label = path, label_style = "text", value = delta }
    else
      summary[#summary + 1] = { { line:gsub("^ ", ""), "muted" } }
    end
  end
  if #files == 0 and #summary == 0 then summary[1] = { { "No files changed", "muted" } } end
  return sha, author, date, body, files, summary
end

-- Registry glyphs: the active set with icons on, plain Unicode without them.
local function icon(kind) return ui.glyph(kind, not icons and "unicode" or nil) end
local branch_icon = icon("branch")
local folder_icon = icon("folder")
local commit_icon = icon("commit")
local repo, directory, message, hosted
local function new_host()
  if not rex.json then return end
  local dir = helper_dir()
  local module = dofile(dir .. "hosted.lua")
  local source
  local wrap
  if ssh_host then
    if not source then
      local file = assert(io.open(dir .. "hosted.py"))
      source = file:read("*a")
      file:close()
    end
    wrap = function(argv) return assert(fs.command(location("/"), argv)) end
  end
  return module.new(ui, rex, dir .. "hosted.py", source, wrap)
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
local function read(...)
  local result, err = git(repo.root, ...)
  if not result then notice(err or "Cannot read Git data") end
  return result
end

local function status()
  -- With renames disabled each NUL-delimited record has exactly one path.
  local raw = read("status", "--porcelain=v1", "-z", "--no-renames", "--untracked-files=normal")
  if not raw then return end
  local base = repo.root:gsub("/$", "") .. "/"
  for change, path in raw:gmatch("([ MADRCUT?!][ MADRCUT?!]) ([^%z]+)%z") do
    local conflict = change:find("U") or change == "DD" or change == "AA"
    local code = conflict and "U" or change:match("%S")
    if code then
      local color = (code == "D" or code == "U") and "danger" or code == "M" and "warning" or "success"
      path = path:gsub("/$", "")
      badges[base .. path] = { code, color }
      for i in path:gmatch("()/") do
        local parent = base .. path:sub(1, i - 1)
        badges[parent] = badges[parent] or { "●", "warning" }
      end
    end
  end
end

local function detect(force)
  directory = panel and panel.loc.path or files:directory()
  local root = git(directory, "rev-parse", "--show-toplevel", "--is-inside-work-tree")
  root = root and root:match("^(.-)\ntrue\n$")
  local previous = repo
  if previous and previous.host ~= ssh_host then previous = nil end
  if not previous or previous.root ~= root then
    if hosted then hosted:cancel() end
    pages, badges, hosted = {}, {}, nil
  end
  if not root then repo = nil return end
  local head = git(root, "symbolic-ref", "--quiet", "--short", "HEAD")
  local detached = not head
  head = head or git(root, "rev-parse", "--short", "HEAD") or "HEAD"
  repo = { root = root, host = ssh_host, head = head:gsub("\n$", ""), detached = detached }
  if force or not previous or previous.root ~= root or previous.head ~= repo.head or not hosted then
    local next_host = new_host()
    if next_host then next_host:detect(root, repo.head) end
    local project = next_host and next_host.project
    local old = hosted and hosted.project
    if previous and previous.root == root and old and project and project.host == old.host
      and project.path == old.path and project.remote == old.remote then
      hosted.head = repo.head
    else
      if hosted then hosted:cancel() end
      hosted, pages.hosted = next_host, nil
    end
  end
end

local function copy(value)
  if not value then return end
  local ok, err = ui.copy_text(value)
  notice(ok and "Copied" or err, ok and "success" or "error")
end

local next_log_time
local function expire_notice(_, now)
  local updated = hosted and hosted:poll()
  if next_log_time and now >= next_log_time then next_log_time, updated = nil, true end
  if early and app then
    local text, kind = early[1], early[2]
    early = nil
    app:notify(text, kind)
    return true
  end
  return updated
end

local function hosted_busy() return hosted and hosted.pending end

local function open_viewer(label, options)
  if manager and not options.hosted_item and not options.log_ref and not options.commit_id then
    local id, err = open_directory(location(options.path), true, true)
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

local function open_hosted(item)
  local label = item.kind == "group" and item.title or item.kind == "run" and "Jobs · " .. item.title
    or hosted:tag(item) .. " · " .. item.title
  return open_viewer(ui.fit_head(label, 64),
    { path = repo.root, project = hosted.project, hosted_item = item })
end

local function open_related(items, sha, branch, subject, commit_refs)
  if #items == 0 then return notice("No related activity in the loaded results", "info") end
  open_hosted({ kind = "group", section = "related", title = "Related · " .. (branch or sha:sub(1, 8)),
    sha = sha, branch = branch, subject = subject, commit_refs = commit_refs, items = items })
end

local function activity_for(view, item)
  if not hosted or not hosted.project or not item or item.children or item.more then return {} end
  local sha = view == "log" and item.id or view == "worktrees" and item.HEAD or item.hash
  return hosted:related(sha, item.host_branch, item.subject), sha, item.host_branch, item.subject
end

local function hosted_branch(ref)
  if not hosted or not hosted.project or not ref then return end
  local prefix = hosted.project.remote .. "/"
  if ref:sub(1, #prefix) == prefix then return ref:sub(#prefix + 1) end
end

local function open_web(url)
  if not url or url == "" then return "No web page available" end
  local result = rex.exec({ "rex", "open", url }, { timeout = 5 })
  if not result or not result.ok then return "Cannot open the web page" end
end

if rex.args.hosted_item then
  repo = { root = assert(rex.args.path) }
  hosted = new_host()
  hosted.project = rex.args.project
  return hosted:detail(rex.args.hosted_item, open_hosted, open_web)
end

local function open_log(ref, label)
  return open_viewer("Git Log · " .. label, { path = repo.root, log_ref = ref, log_label = label })
end

if rex.args.commit_id then
  repo = { root = assert(rex.args.path) }
  local id = rex.args.commit_id
  local commit_refs = ""
  local related, remote_error = rex.args.hosted_context or {}
  if rex.args.project then
    hosted = new_host()
    hosted.project = rex.args.project
  end
  local overview = ui.rich_text{ word_wrap = true }
  local diff = ui.rich_text{}
  local tabs = ui.tabs{ icons = icons, focusable = false, items = {
    { label = "&Overview", icon = "" },
    { label = "&Diff", icon = "" },
  } }
  local view = overview
  local document, authored, date_field, next_date, links_section, overview_dirty
  local function overview_rows()
    date_field.value, next_date = ui.timestamp(authored)
    if links_section then
      local fields = {}
      for _, row in ipairs(related) do
        fields[#fields + 1] = { label = hosted:tag(row), value = { hosted:status(row.state), "  ", row.title } }
      end
      links_section.fields = fields
      links_section.paragraphs = remote_error and { { { remote_error, "warning" } } } or nil
    end
    overview_dirty = false
    return ui.detail_document(document)
  end
  local function load_overview()
    local raw = read((table.unpack or unpack)(show_args(id)))
    if not raw then return end
    local sha, author, date, body, files, summary = parse_commit(raw)
    if not sha then notice("Cannot read commit details") return end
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
    sections[#sections + 1] = { title = "Changed files", fields = files, paragraphs = summary }
    authored, date_field = tonumber(date) or date, { icon = "◷", label = "Date" }
    document = { fields = { { icon = commit_icon, label = "Commit", value = sha },
      { icon = "♙", label = "Author", value = author }, date_field }, sections = sections }
    return overview_rows()
  end
  local function load_diff()
    local raw = read("show", "--no-ext-diff", "--no-textconv", "--no-color", "--no-notes",
      "--format=", "--diff-merges=first-parent", "--patch", id, "--")
    if not raw then return end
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
  local function load_page()
    local rows
    if view == overview then rows = load_overview() else rows = load_diff() end
    if rows then
      view:set_content(rows, true)
      view.loaded = true
    elseif not view.loaded then
      view:set_content{ { { message or "Cannot read commit", "warning" } } }
    end
  end
  local function refresh_commit()
    load_page()
    if hosted and view == overview then
      hosted:commit(id, related, function(data)
        related, remote_error = data.items, data.error
        overview_dirty = true
        if document and view == overview and not overview:selection() and not app.grab then
          overview:set_content(overview_rows(), true)
        end
      end, commit_refs)
    end
  end
  function tabs:on_change(_, index)
    if hosted and hosted.pending then
      hosted:cancel()
      overview.loaded = nil
    end
    app.pulse_start = nil
    view = index == 1 and overview or diff
    app.body[2], app.focus = view, view
    if not view.loaded then refresh_commit() end
  end
  app = ui.app{
    body = ui.column{ tabs, overview }, focus = overview, keys = keys,
    hints = function()
      local list = { ui.views_hint, ui.select_hint, ui.close_hint }
      if #related > 0 then table.insert(list, 2, { "⌃O", "Related ↓", "info" }) end
      return list
    end,
    counter = function(self) return view:counter(self.width) end,
    busy = hosted_busy, on_refresh = refresh_commit,
    on_tick = function(self, now)
      local dirty = expire_notice(self, now)
      if document and view == overview and (overview_dirty or (next_date and now >= next_date))
          and not overview:selection() and not self.grab then
        overview:set_content(overview_rows(), true)
        return true
      end
      return dirty
    end,
    selection_value = function() return id end,
    shortcuts = ui.reader_shortcuts{ title = "Commit", { "Tab / Shift+Tab", "Switch between Overview and Diff", alias = "Enter" },
      { "Ctrl+O", "Open related reviews, issues and CI runs" },
      { "F3", "Refresh the current view" }, { "Ctrl+Y", "Copy the commit ID" } },
    on_layout = function(_, _, height)
      tabs.hidden, tabs.height = height < 2, height >= 4 and 2 or 1
    end,
    on_key = function(_, key, y, x)
      if key == "idle" then return false end
      message = nil
      if key == "tab" or key == "backtab" or key == "open"
        or (key == "click" and not tabs.hidden and y == 1) then
        return tabs:handle(key, y, x)
      elseif key == "web" and hosted then open_related(related, id, nil, nil, commit_refs)
      elseif key == "yank" then copy(id)
      else return false end
      return true
    end,
  }
  refresh_commit()
  return app:run{ id = "commit-view", app = "rex-commit" }
end

-- Git computes the lane layout. Preserve merge and collapse rows rather than
-- trying to infer ancestry from whichever commits fit in the viewport.
local graph_chars = { ["*"] = "●", ["|"] = "│", ["\\"] = "╲", ["/"] = "╱", ["-"] = "─", ["."] = "╮", ["_"] = "─" }
local colors = { "accent", "special", "success", "warning", "info", "danger" }
local function graph(raw, width)
  local parts = {}
  local limit = math.max(2, math.floor(width / 3))
  for i = 1, math.min(#raw, limit) do
    local c = raw:sub(i, i)
    local lane = math.floor(i / 2) % #colors + 1
    parts[#parts + 1] = { graph_chars[c] or c, c == "*" and "focus" or colors[lane] }
  end
  if #raw > limit then parts[#parts + 1] = { "… ", "muted" } end
  return parts
end

-- One row per commit in wide or short panes: graph, subject and refs on the
-- left, hash, author and age on the right. Graph link rows keep merges drawn.
local function compact_commit_rows(item, w, selected, filtered)
  local lane = filtered and "* " or item.graph
  local links = filtered and {} or item.links
  local row = graph(lane, w)
  local date, due = ui.timestamp(item.date, { width = 10 })
  if due then next_log_time = math.min(due, next_log_time or due) end
  -- Fixed widths keep hash, author and age in columns down the list.
  local author = ui.fit_head(item.author, 18)
  author = author .. string.rep(" ", 18 - ui.width(author))
  local age = string.rep(" ", math.max(0, 10 - ui.width(date))) .. date
  local right = { { item.hash:sub(1, 8) .. "  ", "warning" }, { author, "accent" }, { "  " .. age, "muted" } }
  local refs = item.refs ~= "" and ("  " .. branch_icon .. " " .. item.refs:gsub("HEAD %-> ", "HEAD → ")) or ""
  local room = w - ui.measure(row) - ui.measure(right) - 2
  local subject = ui.fit_head(item.subject, math.max(8, room))
  row[#row + 1] = { subject, selected and "selected" or "title" }
  room = room - ui.width(subject)
  if refs ~= "" and room >= 6 then
    refs = ui.fit_head(refs, room)
    row[#row + 1] = { refs, "success" }
    room = room - ui.width(refs)
  end
  if room > 0 then row[#row + 1] = string.rep(" ", room + 2) end
  for _, span in ipairs(right) do row[#row + 1] = span end
  local rows = { row }
  for n = 1, #links do rows[#rows + 1] = graph(links[n], w) end
  return rows
end

local function commit_rows(item, w, selected, filtered, height)
  if item.more then return ui.load_more_row("Load older commits") end
  if w >= 110 or (height and height < 16) then return compact_commit_rows(item, w, selected, filtered) end
  local lane = filtered and "* " or item.graph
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
  meta[#meta + 1] = { " · " .. date, "muted" }
  local rows = { title, meta }
  local marks = hosted and hosted:badges(item.id, nil, item.subject)
  if marks and #marks > 0 then
    local line = graph(continuation, w)
    for _, mark in ipairs(marks) do line[#line + 1] = mark end
    rows[#rows + 1] = line
  end
  if item.refs ~= "" then
    local refs = graph(links[1] or continuation, w)
    refs[#refs + 1] = { branch_icon .. " " .. item.refs:gsub("HEAD %-> ", "HEAD → "), "success" }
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
        graph = lane, root = parents == "", links = {}, search = table.concat({ sha, author, refs, subject }, " ") }
      items[#items + 1] = last
    elseif last then
      last.links[#last.links + 1] = line
    end
  end
  return items
end

local function load_log(view)
  local raw = read("log", "--graph", "--topo-order", "--no-color", "--decorate=short",
    log_format, "-n", tostring(view.limit + 1),
    view.ref or "--all", "--")
  if not raw then return end
  view:set_items(parse_log(raw, view.limit))
  return true
end

local function more(view)
  local next_index = #view.items
  if not view.items[next_index] or not view.items[next_index].more then return end
  local selected = view:current()
  view.limit = view.limit + 100
  if not load_log(view) then
    view.limit = view.limit - 100
  elseif selected and selected.more then
    view:select(next_index)
  end
end

local function new_log_view(ref, label, limit)
  local view
  view = ui.records{
    ref = ref, label = label or "All refs", limit = limit or 100, empty = "No commits yet",
    search_text = function(item) return item.search or "" end,
    render = function(item, w, selected, height, flat) return commit_rows(item, w, selected, flat or view.query ~= "", height) end,
    on_open = function(self, item)
      if item.more then more(self)
      else
        local context = hosted and hosted:related(item.id, nil, item.subject) or {}
        return open_viewer("Commit · " .. item.hash, { path = repo.root, commit_id = item.id,
          project = hosted and hosted.project, hosted_context = context })
      end
    end,
  }
  view.source_search = {
    title = "Commit messages · " .. view.label,
    copy = function(item) return item.id end,
    open = function(item) return view:on_open(item) end,
    run = function(page, query, cursor, done)
      local argv = git_command(repo.root, "log", "--topo-order", "--decorate=short", log_format,
        "--fixed-strings", "--regexp-ignore-case", "--grep=" .. query, "--skip=" .. (cursor or 0),
        "-n", "101", view.ref or "--all", "--")
      page:read_async(argv, { timeout = 20 }, function(result, err)
        if not result or not result.ok then return done(nil, err or result.stderr) end
        local items = parse_log(result.stdout, 100)
        local last = items[#items]
        if last and last.more then table.remove(items) end
        return done(items, nil, last and last.more and (cursor or 0) + 100 or nil)
      end, true)
    end,
  }
  local counter = view.counter
  function view:counter()
    local last = self.items[#self.items]
    if not last or not last.more then return counter(self) end
    if self.query ~= "" then return counter(self) .. "+" end
    if self.index == #self.items then return "More" end
    return self.index .. "/" .. (#self.items - 1) .. "+"
  end
  return view
end

if rex.args.log_ref then
  repo = { root = assert(rex.args.path) }
  local view = new_log_view(rex.args.log_ref, rex.args.log_label)
  local heading = ui.status{ icons = icons, segments = {
    { text = "Git Log", icon = "" }, { text = view.label, tail = true } } }
  app = ui.app{
    body = ui.column{ heading, view }, focus = view, keys = keys, icons = icons,
    search = view, counter = function() return view:counter() end,
    busy = hosted_busy, on_tick = expire_notice,
    hints = function()
      local item = view:current()
      local list = { { "↵", item and item.more and "Load more" or "Details ↓", "success" }, ui.move_hint,
        { "⌃L", "More", "accent" }, ui.refresh_hint, ui.close_hint }
      if #activity_for("log", item) > 0 then table.insert(list, 2, { "⌃O", "Related ↓", "info" }) end
      return list
    end,
    selection_value = function()
      local item = view:current()
      if item and not item.more then return item.id end
    end,
    shortcuts = { title = "Git Log", { "Enter", "Open commit details in a pane below" },
      { "Ctrl+L", "Load 100 older commits" }, { "Ctrl+Y", "Copy the commit ID" },
      { "F3", "Refresh the log" }, { "Esc", "Close Git Log" } },
    on_refresh = function() load_log(view) end,
    on_key = function(_, key)
      if key == "more" then more(view)
      elseif key == "web" and hosted and hosted.project then open_related(activity_for("log", view:current()))
      elseif key == "yank" then
        local item = view:current()
        if item and not item.more then copy(item.id) end
      else return false end
      return true
    end,
  }
  hosted = new_host()
  if hosted then
    local head = git(repo.root, "symbolic-ref", "--quiet", "--short", "HEAD") or ""
    hosted:detect(repo.root, head:gsub("\n$", ""))
    hosted:activity()
  end
  load_log(view)
  return app:run{ id = "git-log-view", app = "rex-git-log" }
end

local function tree_entries(entries)
  for _, entry in ipairs(entries) do
    entry.file, entry.symlink = not entry.is_dir, entry.kind == "link"
  end
  return entries
end
local function ssh_directory(path)
  path = path ~= nil and path ~= "" and path or (panel and panel.loc.path or rex.args.path)
  local entries, err, resolved = fs.list(location(path))
  if not entries then return nil, err end
  return { status = "ok", path = resolved and resolved.path or path, entries = tree_entries(entries) }
end
if manager then
  files = panel.list
  function files:directory() return panel.loc.path end
  function files:display_path(path) return fs.format(location(path)) end
else
  files = assert(ui.file_view{
    source_block = assert(source_block, "Open this browser with the Rex Open Files action"),
    path = rex.args.path, icons = rex.args.icons, on_open = preview, on_edit = edit,
    list_dir = ssh_host and ssh_directory or nil,
    context = function()
      if repo then return { text = repo.head .. (repo.detached and " (detached)" or ""), icon = branch_icon } end
    end,
  })
  if ssh_host then
    function files:display_path(path) return fs.format(location(path)) end
  end
  files.badge = function(entry) return badges[entry.path] end
  files.tab_options = { ui.checkbox{ label = "&Hidden", short = "H", shortcut = "F7",
    action = "toggle_visibility", checked = files.show_hidden, on_change = function(_, checked)
      files:set_show_hidden(checked)
      if app.source then app.source:schedule() end
    end } }

  files.source_search = {
    title = "Find paths", placeholder = "Path…",
    run = function(page, query, cursor, done)
      if ssh_host then
        local base = files:directory():gsub("/$", "") .. "/"
        return fs.search_async(page, location(files:directory()), query, files.show_hidden, function(entries, err)
          if not entries then return done(nil, err) end
          for _, item in ipairs(entries) do item.label = item.path:sub(#base + 1) end
          return done(tree_entries(entries))
        end)
      end
      local argv = { "python3", helper_dir() .. "find.py" }
      argv[#argv + 1] = files:directory()
      argv[#argv + 1] = query
      argv[#argv + 1] = tostring(cursor or 0)
      if not files.show_hidden then argv[#argv + 1] = "--hide-hidden" end
      ui.read_search_json(page, argv, { timeout = 30 }, done)
    end,
    copy = function(item) return ssh_host and fs.format(location(item.path)) or item.path end,
    open = function(item)
      if item.file then return preview(files, item) end
      return open_viewer("Files · " .. item.name, { path = item.path })
    end,
  }
end

local worktree_pane = rex.args.source_block == nil
local tab_items = {
  { id = "files", label = "&Files", icon = "" },
  { id = "log", label = "Git &Log", short = "Log", icon = commit_icon },
  { id = "branches", label = "&Branches", short = "Br", icon = branch_icon },
}
if worktree_pane and not ssh_host then
  -- This viewer starts directly in the worktree, without a shell prompt to report its cwd.
  local path = files:directory():gsub("[^/%w._~-]", function(byte) return ("%%%02X"):format(byte:byte()) end)
  io.write("\27]7;file://" .. path .. "\27\\")
  io.flush()
elseif not worktree_pane then
  table.insert(tab_items, 3, { id = "worktrees", label = "Work&trees", short = "Trees", icon = "" })
end
local tabs = ui.tabs{ icons = icons, items = tab_items }
local hosted_index = #tab_items + 1

local function log_view(limit)
  local view = new_log_view(nil, nil, limit)
  load_log(view)
  return view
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
  if t.current then row[#row + 1] = { " ✓", "success" }
  elseif t.main then rows[#rows + 1] = { { "Primary worktree", "muted" } } end
  local marks = hosted and hosted:badges(t.HEAD, t.host_branch)
  if marks and #marks > 0 then rows[#rows + 1] = marks end
  for _, flag in ipairs({ { t.locked, "Locked", "warning" }, { t.prunable, "Prunable", "danger" } }) do
    local reason, label, style = flag[1], flag[2], flag[3]
    if reason then
      rows[#rows + 1] = { { label, style }, { reason ~= "" and " · " .. reason or "", "text" } }
    end
  end
  return rows
end

local function open_worktree_log(t)
  if not t.HEAD then return notice("This worktree has no commit to show", "info") end
  -- Use the shared repository so a missing worktree folder can still show its commit.
  open_log(t.HEAD, t.commit_label)
end

local function read_worktrees()
  local items, item, head = {}
  local data = read("worktree", "list", "--porcelain", "-z")
  if not data then return nil, message end
  for field in data:gmatch("([^%z]+)%z") do
    local key, value = field:match("^(%S+) ?(.*)$")
    if key == "worktree" then
      item = { id = value, path = value, current = value == repo.root, main = #items == 0 }
      items[#items + 1] = item
    elseif item and key == "HEAD" then
      if not value:match("^0+$") then item.HEAD = value end
      if item.current then head = item.HEAD end
    elseif item then
      item[key] = value
    end
  end
  local upstreams = {}
  if hosted and hosted.project then
    local refs = read("for-each-ref", "--format=%(refname)%00%(upstream:short)", "refs/heads") or ""
    for ref, upstream in refs:gmatch("([^%z\n]+)%z([^\n]*)\n") do upstreams[ref] = hosted_branch(upstream) end
  end
  for _, tree in ipairs(items) do
    if tree.HEAD then tree.commit_label = tree.HEAD == head and "HEAD" or tree.HEAD:sub(1, 8) end
    tree.host_branch = upstreams[tree.branch]
  end
  return items
end

local function worktree_view(existing)
  local items = read_worktrees() or {}
  if existing then existing:set_items(items) return existing end
  local view = ui.records{
    items = items, empty = "No worktrees",
    search_text = function(t)
      return table.concat({ t.path, files:display_path(t.path), t.branch or "", t.HEAD or "", t.commit_label or "" }, " ")
    end,
    render = worktree_rows,
    on_open = function(_, t)
      local dir, err
      if ssh_host then dir, err = ssh_directory(t.path)
      else dir, err = rex.block.call(terminal, "list_dir", { path = t.path, limit = 1 }) end
      if not dir or dir.status ~= "ok" then
        notice("Cannot open worktree: " .. (err or (dir and dir.status) or t.path))
        return nil, message
      end
      return open_viewer("Files · " .. (t.path:match("([^/]+)$") or t.path), { path = t.path })
    end,
  }
  view.source_search = {
    title = "Git worktrees", copy = function(t) return ssh_host and fs.format(location(t.path)) or t.path end,
    open = function(t) return view:on_open(t) end,
    run = function(_, query, _, done)
      local rows, err = read_worktrees()
      return done(rows and ui.match_items(rows, query, view.search_text), err)
    end,
  }
  view:select_id(repo.root)
  return view
end

local function read_branches()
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
  local data = read("for-each-ref", "--sort=refname",
    "--format=%(refname)%00%(objectname)%00%(HEAD)%00%(upstream:short)%00%(upstream:track,nobracket)%00%(subject)%00%(symref)",
    "refs/heads", "refs/remotes")
  if not data then return nil, message end
  for line in data:gmatch("[^\n]+") do
    local ref, hash, head, upstream, tracking, subject =
      line:match("^([^%z]+)%z(%x+)%z(.)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z$")
    if ref then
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
  return branches, nil, roots, current
end

local function branch_view(existing)
  local branches, _, roots, current = read_branches()
  local count = branches and #branches or 0
  roots = roots or {}
  local label = count .. (count == 1 and " branch" or " branches")
  if existing then
    existing.label = label
    existing:set_roots(roots)
    return existing
  end
  local function branch_rows(b, selected, flat)
    local rows = {
      { { b.current and "✓ " or branch_icon .. " ", b.current and "success" or "accent" },
        { flat and b.name or b.label, b.current and "success" or selected and "selected" or "title" },
        { "  " .. b.tracking, "warning" } },
      { { "  " .. b.hash:sub(1, 8) .. "  ", "warning" }, { b.subject, "muted" } },
    }
    if b.upstream ~= "" then rows[3] = { { "  → " .. b.upstream, "info" } } end
    if hosted and hosted.project then
      local marks = hosted:badges(b.hash, b.host_branch, b.subject)
      if #marks > 0 then rows[#rows + 1] = marks end
    end
    return rows
  end
  local view
  view = ui.tree{
    roots = roots, label = label, empty = "No branches yet",
    search_text = function(b) return table.concat({ b.name, b.hash, b.upstream, b.subject }, " ") end,
    render = function(b, _, selected, height, flat) return branch_rows(b, selected, flat or view.query ~= "") end,
    on_open = function(_, b) open_log(b.id, b.name) end,
  }
  view.source_search = {
    title = "Git branches", label = function(b) return b.name end,
    open = function(b) return open_log(b.id, b.name) end,
    run = function(_, query, _, done)
      local rows, err = read_branches()
      return done(rows and ui.match_items(rows, query, view.search_text), err)
    end,
  }
  if current then view:select_id(current) end
  return view
end

local git_help = {
  { section = "Git views" },
  { "Tab", "Next view" },
  { "Shift+Tab", "Previous view" },
  { "Double-click", "Open a Git entry" },
  { "Enter", "Open the selected entry in a pane below" },
  { "← →", "Collapse or expand branch groups" },
  { "Ctrl+Y", "Copy SHA, worktree path or branch name" },
  { "Ctrl+L", "Git Log: load 100 older commits" },
  { "F3", "Refresh the current tab" },
  { "Ctrl+O", "Open related activity for a Git row, or the web page for a hosted row" },
  { "← / →", "Fold or expand hosted sections and CI runs. Enter toggles a branch or opens a detail." },
  { "F7 / F8", "Show or hide merged / closed reviews in the GitHub or GitLab tab" },
  { "Ctrl+G", manager and "Return to Files" or "Return to source directory" },

}
if not worktree_pane then git_help[#git_help + 1] = { "Ctrl+L", "Open the selected worktree’s log in a pane below" } end
local repo_help = { title = "Files & Git" }
for _, row in ipairs(git_help) do table.insert(repo_help, row) end
if not manager then
  for _, row in ipairs(shortcuts) do table.insert(repo_help, row) end
end

local header = ui.status{
  icons = icons,
  segments = function(_, w)
    if active == "worktrees" then return {} end
    if active == "hosted" then
      return { { text = hosted.project.path, tail = true }, { text = app.source and "All activity" or "30 per page" } }
    end
    if active == "branches" then
      return { { text = repo.head, icon = branch_icon }, { text = pages.branches.label } }
    end
    local list = { { text = repo.head .. (repo.detached and " (detached)" or ""), icon = branch_icon },
      { text = pages.log.label, tail = true }, { text = files:display_path(repo.root), icon = folder_icon, tail = true } }
    -- Lead with the shared route badge (Local, SSH → host, Rex → host) when it fits.
    local place = ui.host and (ssh_host and ui.host.remote_place(ssh_host) or ui.host.here(rex))
    local badge = place and ui.host.segment(place, w, icons)
    if badge then table.insert(list, 1, badge) end
    return list
  end,
}

local function hosted_view()
  local view = hosted:overview(open_hosted)
  local function checkbox(state, label, shortcut, action)
    return ui.checkbox{ label = "&" .. label, short = label:sub(1, 1), shortcut = shortcut,
      action = action, checked = true, on_change = function(_, checked)
      view:show_review_state(state, checked)
      if app.source and app.source.view == view then app.source:schedule() end
      app.focus = view
    end }
  end
  view.tab_options = { checkbox("merged", "Merged", "F7", "toggle_visibility"), checkbox("closed", "Closed", "F8", "toggle_closed") }
  return view
end
local factories = { log = log_view, worktrees = worktree_view, branches = branch_view, hosted = hosted_view }

-- From 120 columns Git Log and Branches show the selected commit or branch
-- beside the list; Enter still opens the full view in a pane below.
local detail_view = ui.rich_text{ paragraphs = {}, word_wrap = true }
local detail_token
local function detail_rows(item, result, err)
  if not result or not result.ok then
    return { { { err or (result and result.stderr ~= "" and result.stderr) or "Cannot read Git data", "warning" } } }
  end
  if active == "branches" then
    local rows = { { { branch_icon .. " ", "accent" }, { item.name or item.label or "", "title" } }, "" }
    for line in result.stdout:gmatch("[^\n]+") do
      local hash, subject, age = line:match("^([^%z]*)%z([^%z]*)%z(.*)$")
      if hash then
        rows[#rows + 1] = { { hash .. "  ", "warning" }, subject, { "  " .. (ui.timestamp(tonumber(age) or age)), "faint" } }
      end
    end
    if #rows == 2 then rows[3] = { { "No commits", "muted" } } end
    return rows
  end
  local sha, author, date, body, files, summary = parse_commit(result.stdout)
  if not sha then return { { { "Cannot read commit details", "warning" } } } end
  local title, rest = body:match("^([^\n]*)\n?(.*)$")
  local paragraphs = { { { title ~= "" and title or "(No commit subject)", "title" } } }
  if rest ~= "" then paragraphs[#paragraphs + 1] = rest end
  return ui.detail_document{
    fields = { { icon = commit_icon, label = "Commit", value = sha:sub(1, 12) },
      { icon = "♙", label = "Author", value = author },
      { icon = "◷", label = "Date", value = (ui.timestamp(tonumber(date) or date)) } },
    sections = { { title = "Message", paragraphs = paragraphs },
      { title = "Changed files", fields = files, paragraphs = summary } },
  }
end
local function show_detail(item)
  local token = {}
  detail_token = token
  if not item or item.more or item.children or not repo then return detail_view:set_content({}) end
  local argv
  if active == "log" and item.id then argv = git_command(repo.root, (table.unpack or unpack)(show_args(item.id)))
  elseif active == "branches" and (item.id or item.name) then
    argv = git_command(repo.root, "log", "--no-color", "-n", "20", "--format=%h%x00%s%x00%at", item.id or item.name, "--")
  end
  if not argv then return detail_view:set_content({}) end
  if app.source then return detail_view:set_content({ { { "Details return when the search ends", "faint" } } }) end
  app:read_async(argv, { timeout = 5 }, function(result, err)
    if detail_token ~= token then return false end
    detail_view:set_content(detail_rows(item, result, err))
    return true
  end)
end
local splits = setmetatable({}, { __mode = "k" })
local function with_detail(view)
  if active ~= "log" and active ~= "branches" then return view end
  local split = splits[view] or ui.split{ master = view, detail = detail_view, collapse = "hidden",
    min_side_height = 10, on_select = function(_, item) show_detail(item) end }
  splits[view] = split
  split.shown_key, split.shown_once = nil, nil
  return split
end
local function update_tabs()
  local provider = hosted and hosted.project and hosted.project.provider
  tab_items[hosted_index] = provider and { id = "hosted", label = "&" .. provider, icon = provider == "GitHub" and "" or "" } or nil
  tabs.items = manager and not repo and { tab_items[1] } or tab_items
  return provider
end
local function switch(index)
  local provider = update_tabs()
  tabs.index = (repo or manager) and tabs.items[index] and index or 1
  local next_tab = tabs:current().id
  if active ~= next_tab then
    app:end_source()
    if manager then manager:end_source() end
    if hosted then hosted:cancel() end
    app.pulse_start = nil
  end
  active = next_tab
  if manager and active == "files" then
    tabs.options = nil
    return
  end
  if active ~= "files" and not pages[active] then pages[active] = factories[active]() end
  local view = pages[active] or files
  if active == "hosted" then view:refresh(false)
  elseif active ~= "files" and provider then hosted:activity() end
  app.focus = view
  tabs.options = view.tab_options
  app.body = not manager and not repo and files or active == "files" and ui.column{ tabs, files }
    or ui.column{ tabs, header, with_detail(view) }
  app.shortcuts = (repo or manager) and repo_help or shortcuts
end
tabs.on_change = function(_, _, index) switch(index) end

local function refresh()
  local view = pages[active]
  if active == "files" then
    files:refresh()
    detect(true)
    badges = {}
    if repo then status() end
    switch(1)
    return
  end
  -- The repository or upstream can change outside Rex. Recheck routing before
  -- reading the visible tab, keeping the other tabs' contents and selection.
  detect(active == "hosted")
  update_tabs()
  if not repo or view ~= pages[active] then
    switch(tabs.index)
    return
  end
  if active == "hosted" then view:refresh(true)
  elseif active == "log" then load_log(view)
  elseif active == "worktrees" then worktree_view(view)
  elseif active == "branches" then branch_view(view)
  end
end

local function hints()
  if active == "files" then
    local result = (manager or repo) and { ui.views_hint } or {}
    local item = files:current()
    if item then
      result[#result + 1] = item.file and { "↵", "Preview", "success" } or { "↵", "Toggle folder", "success" }
      result[#result + 1] = move_hint
      result[#result + 1] = item.file and edit_hint or root_hint
      result[#result + 1] = tree_hint
    end
    result[#result + 1] = { "⌫", "Up", "warning" }
    result[#result + 1] = { "⌃G", "Source", "special" }
    result[#result + 1] = ui.refresh_hint
    result[#result + 1] = ui.close_hint
    return result
  end
  local item = pages[active]:current()
  local action = item and item.more and "Load more" or item and item.children and "Toggle"
    or ({ log = "Details ↓", worktrees = "Files ↓", branches = "Git Log ↓", hosted = "Details ↓" })[active]
  local list = { ui.views_hint, ui.move_hint,
    ui.refresh_hint, ui.close_hint }
  if item and item.kind ~= "notice" then table.insert(list, 2, { "↵", action, "success" }) end
  if active == "hosted" and item and item.url then table.insert(list, 2, { "⌃O", "Web", "info" })
  elseif #activity_for(active, item) > 0 then table.insert(list, 2, { "⌃O", "Related ↓", "info" }) end
  if active == "worktrees" and item and item.HEAD then table.insert(list, 2, { "⌃L", "Git Log ↓", "warning" }) end
  return list
end

app = ui.app{
  body = files, keys = keys, shortcuts = shortcuts, hints = hints, icons = icons, option_strip = tabs,
  search = function() return pages[active] or files end,
  selection_value = function()
    local item = (pages[active] or files):current()
    if not item or item.more then return end
    if active == "log" then return item.id end
    if active == "branches" then return item.name or item.label end
    if active == "hosted" then return item.url end
    return ssh_host and item.path and fs.format(location(item.path)) or item.path
  end,
  counter = function() return (pages[active] or files):counter() end,
  message = function() return active == "files" and files.message or nil end,
  busy = hosted_busy, on_tick = expire_notice, on_refresh = refresh,
  before_frame = function()
    if not manager and directory ~= files:directory() then
      detect()
      badges = {}
      if repo then status() end
      switch(1)
    end
  end,
  on_layout = function(_, _, height)
    tabs.hidden = height <= 2
    tabs.height = height >= 4 and 2 or 1
    header.hidden = height <= 4 or active == "worktrees"
  end,
  on_key = function(_, key, value, x)
    if key == "idle" then return false end
    message = nil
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
      local err = open_web(item.url)
      if err then notice(err) end
    elseif key == "web" and hosted and hosted.project and active ~= "hosted" and item then
      open_related(activity_for(active, item))
    elseif key == "yank" and active == "hosted" then
      if item then copy(item.url) end
    elseif key == "yank" and item and not item.more and not item.children then
      copy(item.url or item.name or (ssh_host and item.path and fs.format(location(item.path))) or item.path or item.id)
    else return false end
    return true
  end,
}
if manager then
  table.insert(manager.body, 1, tabs)
  local before, layout, handle = manager.before_frame, manager.on_layout, manager.on_key
  local function update_directory_context()
    if directory ~= panel.loc.path or ssh_host ~= panel.loc.host then
      ssh_host = panel.loc.host
      detect()
      badges = {}
      if repo then status() end
      update_tabs()
    end
  end
  function manager:before_frame(w, h)
    update_directory_context()
    before(self, w, h)
  end
  function manager:on_layout(w, h)
    tabs.hidden, tabs.height = h < 3, h >= 5 and 2 or 1
    layout(self, w, h - (tabs.hidden and 0 or tabs.height))
  end
  function manager:on_key(key, y, x)
    if key == "tab" or key == "backtab" or (key == "click" and not tabs.hidden and y <= tabs.height) then
      return tabs:handle(key, y, x)
    end
    return handle(self, key, y, x)
  end
  local refresh_directory = manager.on_refresh
  function manager:on_refresh()
    refresh_directory()
    directory = nil
  end
  panel.badge = function(entry) return badges[entry.path] end
  panel.branch = function() return repo and repo.head end
  -- Follow the work pane onto another machine. Re-root only while the pane
  -- still shows the place it last followed; a folder the user chose stays.
  local work_block = rex.args.work_block or source_block
  if work_block and ui.host and ui.host.follow and fs.locate then
    local followed, home = panel.loc, not panel.loc.host and panel.loc or nil
    local function reroot(page, where)
      if followed and (panel.loc.host ~= followed.host or panel.loc.path ~= followed.path) then return end
      local loc, err = fs.locate(where)
      -- Right after exit the local shell may not have reported its directory
      -- yet; go back to the local folder Files last showed.
      if not loc and where and where.kind == "local" then loc = home end
      if not loc then return page:notify(err, "warning") end
      panel.visit(loc)
      -- Remember the location as the panel resolved it, so the next change
      -- compares like with like.
      followed = panel.loc
      if not panel.loc.host then home = panel.loc end
    end
    -- A cd in the work pane moves the listing too, under the same rule.
    ui.host.follow(manager, { block = work_block, on_change = reroot, on_cwd = reroot })
    -- If the pane was already remote but Files opened locally, catch up once.
    local now = manager.where
    if now and now.kind ~= "local" and now.kind ~= "unreachable" and not panel.loc.host then reroot(manager, now) end
  end
  -- Watched changes refresh Git badges at most every five seconds.
  local watch_git_at
  panel.on_watch = function()
    local now = os.clock()
    if not watch_git_at or now - watch_git_at >= 5 then watch_git_at, directory = now, nil end
  end
  update_directory_context()
  switch(1)
  local tick = app.on_tick
  function app:on_tick(now)
    local updated = manager:on_tick(now)
    return tick(self, now) or updated
  end
  return manager:run({ id = "files-directory", app = "rex-files" }, function()
    return active == "files" and manager or app
  end)
end
app:run{ id = rex.args.tree and "tree-files-view" or worktree_pane and "worktree-files-view" or "files-view", app = "rex-files" }
