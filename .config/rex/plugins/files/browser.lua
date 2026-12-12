local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local terminal = "com.superlogical.terminal"
local source_block = rex.args.source_block or (rex.args.path and rex.block_id)
local move_hint, tree_hint = ui.move_hint, ui.tree_hint
local edit_hint = { "⌃E", "Edit", "success" }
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
  { "Ctrl+E", "Edit the file in $EDITOR" },
  { "Ctrl+Enter", "Use this folder as the root" },
  { "Ctrl+G", "Go to the source terminal’s directory" },
  { "Ctrl+R", "Refresh the tree" },
  { "Type", "Fuzzy-find files and folders" },
  { section = "Mouse" },
  { "Click", "Select an entry" },
  { "Double-click", "Toggle a folder or preview a file" },
  { "Wheel", "Scroll without changing the selection" },
  { section = "Pane" },
  { "Ctrl+Space → f", "Toggle Files in this tab" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Close Files" },
}

local keys = {
  ["\7"] = "source", ["[103;5u"] = "source",
  ["\1"] = "first", ["[97;5u"] = "first",
  ["\5"] = "edit", ["[101;5u"] = "edit",
  ["\25"] = "yank", ["[121;5u"] = "yank",
  ["\12"] = "more", ["[108;5u"] = "more",
}

local editor_launcher = [[
if [ -z "$EDITOR" ]; then
  printf '%s\n' 'Set EDITOR to edit files.' >&2
  exit 1
fi
exec sh -c 'exec '"$EDITOR"' "$1"' rex-files-editor "$1"
]]

local function split_below(anchor, directory, label, command, interactive)
  return rex.session.new_split{
    anchor_id = anchor, direction = "vertical", side = "after", ratio = 0.45, focus = true,
    layout = { block = {
      flavor = terminal .. ".shell", label = label,
      options = { cwd = directory, command = command, interactive = interactive },
    } },
  }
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
  if err then view.message = "Cannot open pane: " .. err end
end

local function preview(view, entry)
  local file = entry.path
  local leaf = rex.exec{ "sh", "-c", "command -v leaf" }
  if not leaf or not leaf.ok then
    view.message = "Install Leaf on this host to preview files"
    return
  end
  open_file_pane(view, file, "media-file", { "leaf", "open", file })
end

local function edit(view, entry)
  local file = entry.path
  -- The interactive login shell loads EDITOR from the host's shell configuration.
  open_file_pane(view, file, "Editor", { "sh", "-c", editor_launcher, "rex-files", file }, true)
end

local files

-- Keep all Git invocations on the same host and in the directory shown by Files.
-- No shell interpolation, background fetches, optional index writes or external diff tools.
local app
local function git(path, ...)
  if not rex.exec then return end
  local command = { "git", "--no-pager", "--no-optional-locks", "-C", path,
    "-c", "color.ui=false", "-c", "log.showSignature=false", "-c", "core.fsmonitor=false", ... }
  local result, err = app:exec(command, { timeout = 5 })
  if not result or not result.ok then
    return nil, err or (result.stderr or ""):match("[^\r\n]+") or "Git command failed"
  end
  return result.stdout
end

local icons = rex.args.icons ~= false
local function icon(glyph, fallback) return icons and glyph or fallback end
local branch_icon = icon("", "⑂")
local folder_icon = icon("", "▸")
local commit_icon = icon("", "●")
local repo, directory, message, expires
local active, pages, badges = "files", {}, {}
local function notice(text)
  message, expires = text, os.time() + 4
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

local function detect()
  directory = files:directory()
  local root = git(directory, "rev-parse", "--show-toplevel", "--is-inside-work-tree")
  root = root and root:match("^(.-)\ntrue\n$")
  pages, badges, repo = {}, {}, nil
  if not root then return end
  local head = git(root, "symbolic-ref", "--quiet", "--short", "HEAD")
  local detached = not head
  head = head or git(root, "rev-parse", "--short", "HEAD") or "HEAD"
  repo = { root = root, head = head:gsub("\n$", ""), detached = detached }
  status()
end

local function copy(value)
  if not value then return end
  local ok, err = ui.copy_text(value)
  notice(ok and "Copied" or err)
end

local function expire_notice(_, now)
  if message and now >= expires then message = nil return true end
end

local function open_viewer(label, options)
  options.icons = icons
  local _, err = split_below(rex.block_id, options.path, label, ui.relaunch(options))
  if err then notice("Cannot open " .. label .. ": " .. err) end
end

local function open_log(ref, label)
  open_viewer("Git Log · " .. label, { path = repo.root, log_ref = ref, log_label = label })
end

if rex.args.commit_id then
  repo = { root = assert(rex.args.path) }
  local id = rex.args.commit_id
  local overview = ui.rich_text{ word_wrap = true }
  local diff = ui.rich_text{}
  local tabs = ui.tabs{ icons = icons, focusable = false, items = {
    { label = "Overview", short = "Overview", icon = "" },
    { label = "Diff", short = "Diff", icon = "" },
  } }
  local view = overview
  local function load_overview()
    -- NULs separate commit fields from Git's file statistics, even if the
    -- message contains tabs, newlines, or text that looks like a diff.
    local raw = read("show", "--no-ext-diff", "--no-textconv", "--no-color", "--no-notes",
      "--format=%H%x00%an%x00%ai%x00%B%x00", "--diff-merges=first-parent",
      "--numstat", "--shortstat", "--summary", id, "--")
    if not raw then return end
    local sha, author, date, body, stats = raw:match("^([^%z]+)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z(.*)$")
    if not sha then notice("Cannot read commit details") return end
    body = body:gsub("\r\n", "\n"):gsub("\n+$", "")
    local title, rest = body:match("^([^\n]*)\n?(.*)$")
    local rows = { { { author .. "  ·  " .. date, "muted" } }, { { "Commit  " .. sha, "muted" } }, "",
      { { "Message", "heading" } }, { { title ~= "" and title or "(No commit subject)", "title" } } }
    if rest ~= "" then rows[#rows + 1] = rest end
    rows[#rows + 1] = ""
    rows[#rows + 1] = { { "Changed files", "heading" } }
    local files, name_width = {}, 0
    for line in stats:gmatch("[^\r\n]+") do
      local added, removed, path = line:match("^([%d-]+)\t([%d-]+)\t(.+)$")
      if path then
        local delta = added == "-" and { { "Binary", "muted" } }
          or { { "+" .. added, "success" }, "  ", { "−" .. removed, "danger" } }
        local size = ui.width(path)
        name_width = math.max(name_width, size)
        table.insert(delta, 1, path)
        files[#files + 1] = { spans = delta, width = size }
        rows[#rows + 1] = delta
      else
        rows[#rows + 1] = { { line:gsub("^ ", ""), "muted" } }
      end
    end
    -- A long path shouldn't push every other file's counts out of view.
    for _, file in ipairs(files) do
      table.insert(file.spans, 2, string.rep(" ", 2 + math.max(0, math.min(32, name_width) - file.width)))
    end
    if #files == 0 then rows[#rows + 1] = { { "No files changed", "muted" } } end
    return rows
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
      view:set_content(rows)
      view.loaded = true
    elseif not view.loaded then
      view:set_content{ { { message or "Cannot read commit", "warning" } } }
    end
  end
  function tabs:on_change(_, index)
    view = index == 1 and overview or diff
    app.body[2], app.focus = view, view
    if not view.loaded then load_page() end
  end
  app = ui.app{
    body = ui.column{ tabs, overview }, focus = overview, keys = keys,
    hints = { { "Tab", "Views", "accent" }, { "⇧←→", "Select", "accent" }, ui.close_hint },
    counter = function(self) return view:counter(self.width) end,
    message = function() return message end, on_tick = expire_notice, on_refresh = load_page,
    selection_value = function() return id end,
    shortcuts = { title = "Commit", { "Tab / Shift+Tab", "Switch between Overview and Diff", alias = "Enter" },
      { "Arrows", "Move the text cursor" }, { "Drag / Shift+arrows", "Select text across lines" },
      { "Ctrl+A", "Select all text in the current tab" }, { "Wheel / PgUp / PgDn", "Scroll the current view" },
      { "Ctrl+R", "Refresh the current view" }, { "Ctrl+Y", "Copy the commit ID" }, { "Esc", "Close commit details" } },
    on_layout = function(_, _, height)
      tabs.hidden, tabs.height = height < 2, height >= 4 and 2 or 1
    end,
    on_key = function(_, key, y, x)
      if key == "idle" then return false end
      message = nil
      if key == "tab" or key == "backtab" or key == "open"
        or (key == "click" and not tabs.hidden and y == 1) then
        return tabs:handle(key, y, x)
      elseif key == "yank" then copy(id)
      else return false end
      return true
    end,
  }
  load_page()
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

local function commit_rows(item, w, selected, filtered)
  if item.more then return { { { "↓  Load older commits", "accent" } } } end
  local lane = filtered and "* " or item.graph
  local continuation = filtered and "  " or lane:gsub("%*", item.root and " " or "|")
  local links = filtered and {} or item.links
  local title = graph(lane, w)
  title[#title + 1] = { item.subject, selected and "selected" or "title" }
  local meta = graph(item.refs == "" and links[1] or continuation, w)
  local short = item.hash:sub(1, 8)
  meta[#meta + 1] = { short .. "  ", "warning" }
  meta[#meta + 1] = { ui.fit_head(item.author, math.max(4, w - ui.measure(meta) - ui.width(item.date) - 3)), "accent" }
  meta[#meta + 1] = { " · " .. item.date, "muted" }
  local rows = { title, meta }
  if item.refs ~= "" then
    local refs = graph(links[1] or continuation, w)
    refs[#refs + 1] = { branch_icon .. " " .. item.refs:gsub("HEAD %-> ", "HEAD → "), "success" }
    rows[#rows + 1] = refs
  end
  for n = 2, #links do rows[#rows + 1] = graph(links[n], w) end
  return rows
end

local function load_log(view)
  local raw = read("log", "--graph", "--topo-order", "--no-color", "--decorate=short",
    "--format=%x00%H%x00%P%x00%h%x00%an%x00%ar%x00%D%x00%s", "-n", tostring(view.limit + 1),
    view.ref or "--all", "--")
  if not raw then return end
  local items, last = {}
  for line in raw:gmatch("[^\n]+") do
    local lane, sha, parents, hash, author, date, refs, subject =
      line:match("^(.-)%z(%x+)%z([^%z]*)%z(%x+)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z(.*)$")
    if sha then
      if #items == view.limit then
        items[#items + 1] = { id = "more", more = true }
        break
      end
      last = { id = sha, hash = hash, author = author, date = date, subject = subject, refs = refs,
        graph = lane, root = parents == "", links = {}, search = table.concat({ sha, author, refs, subject }, " ") }
      items[#items + 1] = last
    elseif last then
      last.links[#last.links + 1] = line
    end
  end
  view:set_items(items)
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
    render = function(item, w, selected) return commit_rows(item, w, selected, view.query ~= "") end,
    on_open = function(self, item)
      if item.more then more(self)
      else open_viewer("Commit · " .. item.hash, { path = repo.root, commit_id = item.id }) end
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
  local heading = ui.status{ left = { { "  Git Log  ", "title" }, { view.label, "warning" } } }
  app = ui.app{
    body = ui.column{ heading, view }, focus = view, keys = keys, icons = icons,
    search = view, counter = function() return view:counter() end,
    message = function() return message end, on_tick = expire_notice,
    hints = function()
      local item = view:current()
      return { { "↵", item and item.more and "Load more" or "Details ↓", "success" }, ui.move_hint,
        { "⌃L", "More", "accent" }, { "⌃R", "Refresh", "info" }, ui.close_hint }
    end,
    selection_value = function()
      local item = view:current()
      if item and not item.more then return item.id end
    end,
    shortcuts = { title = "Git Log", { "Enter", "Open commit details in a pane below" },
      { "Ctrl+L", "Load 100 older commits" }, { "Ctrl+Y", "Copy the commit ID" },
      { "Ctrl+R", "Refresh the log" }, { "Esc", "Close Git Log" } },
    on_refresh = function() load_log(view) end,
    on_key = function(_, key)
      if key == "more" then more(view)
      elseif key == "yank" then
        local item = view:current()
        if item and not item.more then copy(item.id) end
      else return false end
      return true
    end,
  }
  load_log(view)
  return app:run{ id = "git-log-view", app = "rex-git-log" }
end

files = assert(ui.file_view{
  source_block = assert(source_block, "Open this browser with the Rex Open Files action"),
  path = rex.args.path, icons = rex.args.icons, on_open = preview, on_edit = edit,
})
files.badge = function(entry) return badges[entry.path] end

local worktree_pane = rex.args.source_block == nil
local tab_items = {
  { id = "files", label = "Files", short = "Files", icon = "" },
  { id = "log", label = "Git Log", short = "Log", icon = "" },
  { id = "branches", label = "Branches", short = "Refs", icon = branch_icon },
}
if worktree_pane then
  -- This viewer starts directly in the worktree, without a shell prompt to report its cwd.
  local path = files:directory():gsub("[^/%w._~-]", function(byte) return ("%%%02X"):format(byte:byte()) end)
  io.write("\27]7;file://" .. path .. "\27\\")
  io.flush()
else
  table.insert(tab_items, 3, { id = "worktrees", label = "Worktrees", short = "Trees", icon = "" })
end
local tabs = ui.tabs{ icons = icons, items = tab_items }

local function log_view(limit)
  local view = new_log_view(nil, nil, limit)
  load_log(view)
  return view
end

local function worktree_rows(t, w, selected)
  local path = files:display_path(t.path)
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
  field(folder_icon, ui.fit_tail(path, path_width), "warning", selected and "selected" or "title")
  field(branch_icon, ui.fit_tail(branch, branch_width), "accent")
  if not t.bare then field(commit_icon, hash, "warning") end
  if t.current then row[#row + 1] = { " ✓", "success" }
  elseif t.main then rows[#rows + 1] = { { "Primary worktree", "muted" } } end
  for _, flag in ipairs({ { t.locked, "Locked", "warning" }, { t.prunable, "Prunable", "danger" } }) do
    local reason, label, style = flag[1], flag[2], flag[3]
    if reason then
      rows[#rows + 1] = { { label, style }, { reason ~= "" and " · " .. reason or "", "text" } }
    end
  end
  return rows
end

local function open_worktree_log(t)
  if not t.HEAD then return notice("This worktree has no commit to show") end
  -- Use the shared repository so a missing worktree folder can still show its commit.
  open_log(t.HEAD, t.commit_label)
end

local function worktree_view()
  local items, item, head = {}
  local data = read("worktree", "list", "--porcelain", "-z")
  for field in (data or ""):gmatch("([^%z]+)%z") do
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
  for _, tree in ipairs(items) do
    if tree.HEAD then tree.commit_label = tree.HEAD == head and "HEAD" or tree.HEAD:sub(1, 8) end
  end
  local view = ui.records{
    items = items, empty = "No worktrees",
    search_text = function(t)
      return table.concat({ t.path, files:display_path(t.path), t.branch or "", t.HEAD or "", t.commit_label or "" }, " ")
    end,
    render = worktree_rows,
    on_open = function(_, t)
      local dir, err = rex.block.call(terminal, "list_dir", { path = t.path, limit = 1 })
      if not dir or dir.status ~= "ok" then
        return notice("Cannot open worktree: " .. (err or (dir and dir.status) or t.path))
      end
      open_viewer("Files · " .. (t.path:match("([^/]+)$") or t.path), { path = t.path })
    end,
  }
  view:select_id(repo.root)
  return view
end

local function branch_view()
  local roots, folders, current, count = {}, {}, nil, 0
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
    "--format=%(refname)%00%(objectname:short)%00%(HEAD)%00%(upstream:short)%00%(upstream:track,nobracket)%00%(subject)%00%(symref)",
    "refs/heads", "refs/remotes")
  for line in (data or ""):gmatch("[^\n]+") do
    local ref, hash, head, upstream, tracking, subject =
      line:match("^([^%z]+)%z(%x+)%z(.)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z$")
    if ref then
      count = count + 1
      local kind, name = ref:match("^refs/([^/]+)/(.+)$")
      local parent = group(nil, kind == "heads" and "Local" or "Remotes")
      for prefix in name:gmatch("([^/]+)/") do parent = group(parent, prefix) end
      if head == "*" then current = ref end
      parent.children[#parent.children + 1] = {
        id = ref, name = name, label = name:match("[^/]+$"), hash = hash, current = head == "*",
        upstream = upstream, tracking = tracking, subject = subject,
      }
    end
  end
  local view
  view = ui.tree{
    roots = roots, label = count .. (count == 1 and " branch" or " branches"), empty = "No branches yet",
    search_text = function(b) return table.concat({ b.name, b.hash, b.upstream, b.subject }, " ") end,
    render = function(b, _, selected)
      local rows = {
        { { b.current and "✓ " or branch_icon .. " ", b.current and "success" or "accent" },
          { view.query ~= "" and b.name or b.label, b.current and "success" or selected and "selected" or "title" },
          { "  " .. b.tracking, "warning" } },
        { { "  " .. b.hash .. "  ", "warning" }, { b.subject, "muted" } },
      }
      if b.upstream ~= "" then rows[3] = { { "  → " .. b.upstream, "info" } } end
      return rows
    end,
    on_open = function(_, b) open_log(b.id, b.name) end,
  }
  if current then view:select_id(current) end
  return view
end

local tab_hint = { "Tab", "Views", "accent" }
local git_help = {
  { section = "Git views" },
  { "Tab", "Next view" },
  { "Shift+Tab", "Previous view" },
  { "Double-click", "Open a Git entry" },
  { "Enter", "Open the selected entry in a pane below" },
  { "← →", "Collapse or expand branch groups" },
  { "Ctrl+Y", "Copy SHA, worktree path or branch name" },
  { "Ctrl+L", "Git Log: load 100 older commits" },
  { "Ctrl+R", "Refresh Git data and files" },
  { "Ctrl+G", "Return to source directory" },

}
if not worktree_pane then git_help[#git_help + 1] = { "Ctrl+L", "Open the selected worktree’s log in a pane below" } end
local repo_help = { title = "Files & Git" }
for _, row in ipairs(git_help) do table.insert(repo_help, row) end
for _, row in ipairs(shortcuts) do table.insert(repo_help, row) end

local header = ui.status{
  left = function()
    if active == "worktrees" then return {} end
    if active == "branches" then return { { "  " .. pages.branches.label, "muted" } } end
    return { { "  " .. branch_icon .. " ", "accent" }, { repo.head, "title" },
      { repo.detached and " (detached)" or "", "warning" } }
  end,
  right = function()
    local view = pages[active]
    if active ~= "log" then return {} end
    return { { ui.fit_tail(view.label, math.floor(app.width * 0.6)) .. " ", view.ref and "success" or "muted" } }
  end,
}

local factories = { log = log_view, worktrees = worktree_view, branches = branch_view }
local function switch(index)
  tabs.index = repo and index or 1
  active = tabs:current().id
  if active ~= "files" and not pages[active] then pages[active] = factories[active]() end
  local view = pages[active] or files
  app.focus = view
  app.body = not repo and files or active == "files" and ui.column{ tabs, files } or ui.column{ tabs, header, view }
  app.shortcuts = repo and repo_help or shortcuts
end
tabs.on_change = function(_, _, index) switch(index) end

local function refresh()
  local old = pages[active]
  local selected = old and old:current()
  files:refresh()
  detect()
  if repo and active == "log" then pages.log = log_view(old.limit) end
  switch(tabs.index)
  if old and pages[active] then
    local view = pages[active]
    if old.query ~= "" then view:filter(old.query) end
    if selected then view:select_id(selected.id) end
  end
end

local function hints()
  if active == "files" then
    local result = repo and { tab_hint } or {}
    local item = files:current()
    if item then
      result[#result + 1] = item.file and { "↵", "Preview", "success" } or { "↵", "Toggle folder", "success" }
      result[#result + 1] = move_hint
      result[#result + 1] = item.file and edit_hint or root_hint
      result[#result + 1] = tree_hint
    end
    result[#result + 1] = { "⌫", "Up", "warning" }
    result[#result + 1] = { "⌃G", "Source", "special" }
    result[#result + 1] = { "⌃R", "Refresh", "info" }
    result[#result + 1] = ui.close_hint
    return result
  end
  local item = pages[active]:current()
  local action = item and item.more and "Load more" or item and item.children and "Toggle"
    or ({ log = "Details ↓", worktrees = "Files ↓", branches = "Git Log ↓" })[active]
  local list = { tab_hint, { "↵", action, "success" }, ui.move_hint,
    { "⌃R", "Refresh", "info" }, ui.close_hint }
  if active == "worktrees" and item and item.HEAD then table.insert(list, 2, { "⌃L", "Git Log ↓", "warning" }) end
  return list
end

app = ui.app{
  body = files, keys = keys, shortcuts = shortcuts, hints = hints, icons = icons,
  search = function() return pages[active] or files end,
  selection_value = function()
    local item = (pages[active] or files):current()
    if not item or item.more then return end
    if active == "log" then return item.id end
    if active == "branches" then return item.name or item.label end
    return item.path
  end,
  counter = function() return (pages[active] or files):counter() end,
  message = function() return message or active == "files" and files.message or nil end,
  on_tick = expire_notice, on_refresh = refresh,
  before_frame = function()
    if directory ~= files:directory() then
      detect()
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
    if not repo then return false end
    if key == "tab" or key == "backtab" or
      (key == "click" and not tabs.hidden and value <= tabs.height) then
      tabs:handle(key, value, x)
      return true
    end
    if active == "files" then return false end
    local view = pages[active]
    local item = view:current()
    if key == "source" then
      files:handle("source")
      switch(1)
    elseif key == "more" and active == "log" then more(view)
    elseif key == "more" and active == "worktrees" and item then open_worktree_log(item)
    elseif key == "yank" and item and not item.more and not item.children then
      copy(item.name or item.path or item.id)
    else return false end
    return true
  end,
}
app:run{ id = worktree_pane and "worktree-files-view" or "files-view", app = "rex-files" }
