-- Each native Rex pane owns one listing. Only locations and notifications cross panes.
local M = {}
function M.footer_order(ui)
  return ui.action_order{ "Ctrl+G", "Ctrl+D", "F3", "F4", "Ctrl+H" }
end

local function at(loc, path) return { host = loc.host, path = path } end
local function child(loc, name) return at(loc, loc.path:gsub("/$", "") .. "/" .. name) end
local function parent(loc)
  local path = loc.path:match("^(.*)/[^/]+$")
  return at(loc, path and path ~= "" and path or "/")
end
local function same(a, b) return a.host == b.host and a.path == b.path end
local function by_name(a, b)
  local x, y = a.name:lower(), b.name:lower()
  if x == y then return a.name < b.name end
  return x < y
end

local function sort_orders(G)
  return {
    { label = "Name" + G.sep + "A to Z" }, { label = "Name" + G.sep + "Z to A", reverse = true },
    { label = "Size" + G.sep + "largest first", field = "size", reverse = true },
    { label = "Size" + G.sep + "smallest first", field = "size" },
    { label = "Modified" + G.sep + "newest first", field = "mtime", reverse = true },
    { label = "Modified" + G.sep + "oldest first", field = "mtime" },
  }
end

local function sort_entries(items, order)
  table.sort(items, function(a, b)
    if a.is_dir ~= b.is_dir then return a.is_dir end
    if order.field then
      local x, y = a[order.field] or 0, b[order.field] or 0
      if x ~= y then
        if order.reverse then return x > y end
        return x < y
      end
    elseif order.reverse then return by_name(b, a) end
    return by_name(a, b)
  end)
end

-- Sum immediate regular files. Folders and links are never traversed for a status line.
local function totals(ui, entries)
  local dirs, files, links, other, bytes = 0, 0, 0, 0, 0
  for _, e in pairs(entries) do
    if e.kind == "directory" then dirs = dirs + 1
    elseif e.kind == "file" then files, bytes = files + 1, bytes + e.size
    elseif e.kind == "link" then links = links + 1
    else other = other + 1 end
  end
  return { folders = dirs, files = files, links = links, other = other,
    total = dirs + files + links + other, size = ui.file_size(bytes) }
end

local function directory_metrics(counts, shown)
  local metrics = {}
  local function add(icon, style, value, label, short)
    metrics[#metrics + 1] = { icon = icon, style = style, value = tostring(value), label = label, short = short }
  end
  add("folder", "accent", counts.folders, counts.folders == 1 and "folder" or "folders", "dir")
  add("file", "info", counts.files, counts.files == 1 and "file" or "files", "file")
  if counts.links > 0 then add("link", "special", counts.links, counts.links == 1 and "link" or "links", "ln") end
  if counts.other > 0 then add("other", "warning", counts.other, "other", "etc") end
  add("storage", "success", counts.size)
  if shown < counts.total then add("visible", "bright", shown, "shown", "vis") end
  return metrics
end

-- Ctrl+P lists the commands and their shortcuts by intent.
local sections = { "Navigate", "Create", "Transfer", "Change", "View" }
local section_of = {
  path = "Navigate", open = "Navigate", parent = "Navigate", history = "Navigate", hotlist = "Navigate",
  root = "Navigate", find = "Navigate", switch_pane = "Navigate",
  touch = "Create", mkdir = "Create", symlink = "Create", archive = "Create",
  transfer_copy = "Transfer", move = "Transfer", copy_as = "Transfer", replace = "Transfer", compare = "Transfer",
  mark = "Transfer",
  edit = "Change", rename = "Change", chmod = "Change", remove = "Change", extract = "Change",
  preview = "View", refresh = "View", info = "View", sort = "View", hidden = "View", new_pane = "View",
}

-- These act on the rows on screen, so they need rows that were just read.
local changes_files = {}
for action, section in pairs(section_of) do
  if section == "Create" or section == "Transfer" and action ~= "mark" or section == "Change" and action ~= "edit" then
    changes_files[action] = true
  end
end

local function command_list(G)
  return {
    { "F2", "Path", "path", "Open a local or SSH path", "folder_open" },
    { "F3", "View", "preview", "Preview a file or folder", "visible" },
    { "F4", "Edit", "edit", "Open in editor", "pencil" },
    { "F5", "Copy", "transfer_copy", "Copy to a path or Files pane", "copy" },
    { "F6", "Move", "move", "Move to a path or Files pane", "move" },
    { "F7", "New folder", "mkdir", "Create a directory", "new_folder" },
    { "F8", "Delete", "remove", "Delete marked or selected items", "trash" },
    { "F9", "Open as root", "root", "Use this folder as root", "root" },
    { "F11", "Compare", "compare", "Mark differences between two panes", "diff" },
    { "Ctrl+R", "Refresh", "refresh", "Reload this directory", "refresh" },
    { "Ctrl+H", "Show hidden files", "hidden", "Toggle dotfiles", "hidden" },
    { "", "Hotlist", "hotlist", "Save or revisit a directory", "bookmark" },
    { "Alt+A", "Create archive", "archive", "Pack selection into a .tar.gz", "archive" },
    { "Alt+C", "Copy As", "copy_as", "Copy to a new path", "clone" },
    { "Alt+R", "Replace file", "replace", "Overwrite matching files or links", "replace" },
    { "Alt+X", "Extract archive", "extract", "Unpack into a new folder", "extract" },
    { "Alt+P", "Permissions", "chmod", "Set permissions in octal", "mode" },
    { "Alt+L", "Create symlink", "symlink", "Link to this item on the same host", "link" },
    { "Ctrl+E", "Rename", "rename", "Rename the current item", "rename" },
    { "Alt+N", "New Files pane", "new_pane", "Open this directory in a new pane", "new_pane" },
    { "Ctrl+N", "New file", "touch", "Create an empty file", "file" },
    { "Ctrl+G", "Properties", "info", "Show file or folder properties", "info" },
    { "Ctrl+S", "Sort", "sort", "Sort by name, size or date", "sort" },
    { "Ctrl+Y", "History", "history", "Revisit a directory", "history" },
    { "/", "Find", "find", "Search this directory recursively", "search" },
    { "Space", "Mark", "mark", "Toggle a mark and advance", "checked" },
    { "Alt+W", "Switch pane", "switch_pane", "Focus another Files pane", "switch_pane" },
    { tostring(G.key_backspace), "Parent", "parent", "Go up one directory", "level_up" },
    { tostring(G.key_enter), "Open", "open", "Toggle a folder or preview a file", "open_link" },
  }
end

function M.new(ui, fs, ops, opts)
  local G = ui.glyphs
  local sorts, commands = sort_orders(G), command_list(G)
  local app, published
  local prefs = opts.preferences or ui.preferences("files")
  local panes, transfer_ui = opts.panes, opts.transfer_ui
  local pane_label = panes and ("#" .. panes.id:sub(-8)) or "Files"
  local panel = { loc = opts.start, entries = {}, children = {}, history = {}, marks = {}, order = sorts[1],
    hidden = prefs:get("hidden", false),
    -- By path: folders that wait for their first rows, that are observed, and
    -- the reason why the rows of one are old.
    opening = {}, observed = {}, old = {} }

  local function mark_count()
    local count = 0
    for _ in pairs(panel.marks) do count = count + 1 end
    return count
  end
  local function publish_marks()
    if panes and panes.set_marks then
      local n = mark_count()
      if n ~= panel.published_marks then
        local ok = panes.set_marks(panel.loc, n)
        if ok then panel.published_marks = n end
      end
    end
  end

  local function remember(loc)
    for i, item in ipairs(panel.history) do
      if same(item.loc, loc) then table.remove(panel.history, i) break end
    end
    table.insert(panel.history, 1, { label = fs.format(loc), loc = loc })
  end

  -- The folder on screen and the folders open in it are queries, one for each
  -- host and path. An answer nobody shows is dropped, so none is ever offered as
  -- a new one. folders holds the answer that is on screen for each path. Rows are
  -- copies, since the tree writes into them and the cache compares its answers.
  local folders = {}
  local function key_of(loc) return { "files", "folder", loc.host or "", loc.path } end
  local function rows_of(answer)
    local rows = {}
    for i, item in ipairs(answer.items) do
      local row = {}
      for name, value in pairs(item) do row[name] = value end
      rows[i] = row
    end
    return rows
  end

  -- Keep the raw listings so filtering or folding a folder preserves its marks.
  local function populate(reset)
    local retained, children = {}, {}
    local function nodes(entries)
      local visible = {}
      for _, entry in ipairs(entries) do
        entry.id = entry.path
        if panel.marks[entry.path] then retained[entry.path] = entry end
        if entry.is_dir then
          local cached = panel.children[entry.path]
          if panel.restoring and panel.restoring.folders[entry.path] then
            panel.restoring.folders[entry.path] = nil
            panel.opening[entry.path] = not cached or nil
          end
          if not cached and not panel.opening[entry.path] then panel.list:collapse(entry) end
          children[entry.path] = cached
          entry.collapsed = true
          entry.children = cached and nodes(cached) or {}
        end
        if panel.hidden or entry.name:sub(1, 1) ~= "." then visible[#visible + 1] = entry end
      end
      sort_entries(visible, panel.order)
      return visible
    end
    local roots = nodes(panel.entries)
    panel.visible_roots = #roots
    if panel.restoring and panel.counts and not next(panel.opening) then
      panel.restoring.position.partial, panel.restoring = nil, nil
    end
    panel.children, panel.marks, panel.list.marked = children, retained, {}
    for path in pairs(retained) do panel.list.marked[path] = true end
    panel.list:set_roots(roots, reset)
    if not reset then publish_marks() end
  end

  local function list_folder(loc, exec)
    local items, err, resolved = fs.list(loc, exec)
    if not items then return nil, err or "Cannot read directory" end
    return { loc = resolved or loc, items = items }
  end

  -- Read a folder and, when it is the one on screen, the folders open in it.
  -- Nothing on screen changes before show_listing gets the whole answer.
  local function read_folder(loc, exec)
    local answer, err = list_folder(loc, exec)
    if not answer then return nil, err end
    local found = { loc = answer.loc, answer = answer, children = {}, failed = {} }
    local function open_folders(entries)
      for _, entry in ipairs(entries) do
        if entry.is_dir and panel.children[entry.path] then
          local inner, problem = list_folder(at(loc, entry.path), exec)
          found.children[entry.path] = inner
          if inner then open_folders(inner.items)
          else found.failed[entry.path], found.warning = problem, found.warning or problem end
        end
      end
    end
    if same(panel.loc, found.loc) then open_folders(answer.items) end
    return found
  end

  -- A visit on its way, and a write that lists this folder itself, hold back
  -- its other reads. Rows that an expansion waits for still come.
  local function visiting()
    return app ~= nil and app.readers ~= nil and app.readers.folder ~= nil and panel.visiting or nil
  end
  local function held()
    local writing = panel.writing
    -- A write that broke off lists nothing any more.
    if writing and writing.thread and coroutine.status(writing.thread) == "dead" then writing = nil end
    return visiting() ~= nil or writing ~= nil and same(writing.loc, panel.loc)
  end

  -- Observe what is on screen and nothing else.
  local folder_changed
  -- Signing in again unasked could lock the user out.
  local function worth_repeating(loc, err) return not (loc.host and ui.host.sign_in_failed(err)) end
  -- What was held back after such a failure stays so until somebody asks.
  local function given_up(path)
    local problem = panel.old[path] or path == panel.loc.path and panel.failed
    return problem and not worth_repeating(panel.loc, problem)
  end
  local function sync_folders(asked)
    local wanted, wait = { [panel.loc.path] = true }, held()
    panel.holding = wait
    for path in pairs(panel.children) do wanted[path] = true end
    for path in pairs(panel.opening) do wanted[path] = true end
    for path in pairs(panel.observed) do
      if not wanted[path] then
        app:unobserve("folder:" .. path)
        panel.observed[path], folders[path], panel.old[path] = nil, nil, nil
      end
    end
    for path in pairs(wanted) do
      local loc = at(panel.loc, path)
      local pause = not panel.opening[path]
        and (wait or panel.observed[path] == "paused" and not asked and given_up(path))
      panel.observed[path] = pause and "paused" or "reads"
      app:observe("folder:" .. path, {
        -- Coming back to the tab reads again what is older than this.
        key = key_of(loc), keep = 0, stale = #(panel.entries or {}) > 2000 and 60 or 5,
        enabled = not pause,
        recover = function(err) return worth_repeating(loc, err) and 2 or nil end,
        fetch = function(exec) return list_folder(loc, exec) end,
      }, function(answer, result) folder_changed(path, answer, result) end)
    end
  end
  local function forget_folders()
    for path in pairs(panel.observed) do app:unobserve("folder:" .. path) end
    folders, panel.observed, panel.old = {}, {}, {}
  end
  -- Hand over an answer that a visit or a write has read.
  local function store(path, answer)
    app:unobserve("folder:" .. path)
    ui.queries(app.host):set(key_of(at(panel.loc, path)), answer)
    folders[path], panel.old[path] = answer, nil
  end

  local function show_listing(found)
    local loc, changed = found.loc, not same(panel.loc, found.loc)
    if changed then
      -- What a search found belongs to the folder that is left.
      app:end_source()
      panel.following = nil
      forget_folders()
      panel.marks, panel.children, panel.opening, panel.restoring = {}, {}, {}, nil
      panel.list:filter("")
    end
    panel.list.loading, panel.failed, panel.reveal = nil, nil, nil
    panel.shown = (panel.shown or 0) + 1
    panel.loc, panel.entries, panel.list.empty = loc, rows_of(found.answer), "Empty directory"
    panel.counts = totals(ui, panel.entries)
    if found.children then
      store(loc.path, found.answer)
      -- A folder opened during the read was not part of it and keeps its rows.
      for path, answer in pairs(found.children) do
        panel.children[path] = rows_of(answer)
        store(path, answer)
      end
      -- So does one that failed, unless it never had any.
      for path, problem in pairs(found.failed) do
        if folders[path] then
          -- Its query knows nothing of this failure, so it starts over.
          app:unobserve("folder:" .. path)
          panel.old[path] = problem
        else panel.children[path] = nil end
      end
    end
    -- A new location is not a change; only a refresh of the same one glows.
    panel.list.quiet = changed or nil
    populate(changed)
    panel.list.quiet = nil
    if changed then panel.list:select(1) end
    sync_folders()
    remember(loc)
    if panes and (not published or not same(published, loc)) then
      local ok, err = panes.publish(loc)
      if not ok then
        published = nil
        return err or "Could not publish this Files pane’s directory"
      end
      published, panel.published_marks = loc, 0
      -- A later folder replaces this, and closing does not wait for it.
      app:effect("pane-label", function(exec)
        panes.relabel(loc, exec)
        return false
      end, { quiet = true })
    end
    return found.warning
  end

  -- A listing that failed on another machine reads as a state with its next
  -- step, not as ssh's own words.
  local function failure_state(loc, err)
    local text = tostring(err or "Cannot read directory")
    local lower = text:lower()
    local host = loc.host
    if host and ui.host.sign_in_failed(text) then
      return { title = "Sign-in to " .. host .. " failed", key = "Ctrl+R", hint = "Retry",
        actions = { { nil, "Sign in with ssh in the pane first" } } }
    end
    if host and (lower:find("did not answer", 1, true) or lower:find("timed out", 1, true)
        or lower:find("unreachable", 1, true) or lower:find("refused", 1, true)) then
      return { title = host .. " did not answer", key = "Ctrl+R", hint = "Retry" }
    end
    return { title = text, key = "Ctrl+R", hint = "Retry" }
  end

  -- The rows of the last good read stay. Only a folder that was never read
  -- gives its place to the reason.
  local function read_failed(err)
    panel.list.loading, panel.failed = nil, err
    panel.shown = (panel.shown or 0) + 1
    if panel.counts then return end
    panel.entries, panel.list.empty = {}, failure_state(panel.loc, err)
    populate(not panel.restoring)
  end

  -- A visit or a write could not list this folder. Its query knows nothing of
  -- that, so it starts over.
  local function listing_failed(err)
    read_failed(err)
    local path = panel.loc.path
    app:unobserve("folder:" .. path)
    panel.observed[path] = given_up(path) and "paused" or nil
  end

  -- An answer for a folder on screen, or the reason why there is no newer one.
  -- Each folder keeps its rows and says so itself.
  function folder_changed(path, answer, result)
    local root, failure = path == panel.loc.path, result.error
    if failure then
      if root then
        read_failed(failure)
        sync_folders()
      elseif answer then
        panel.old[path] = failure
        app.needs_frame = true
      else
        panel.opening[path] = nil
        populate()
        sync_folders()
      end
      app:notify(failure, "warning")
    elseif root then
      if answer == folders[path] and not panel.failed then return end
      folders[path] = answer
      local reveal = panel.reveal
      local warning = show_listing{ loc = answer.loc, answer = answer,
        -- A link that leads elsewhere now is another folder.
        children = not same(answer.loc, panel.loc) and {} or nil, failed = {} }
      if warning then app:notify(warning, "warning") end
      if reveal then
        panel.list:select_id(reveal)
        local chosen = panel.list:current()
        if not chosen or chosen.path ~= reveal then
          app:notify("Missing or hidden" + G.sep + ui.display(reveal), "warning")
        end
      end
    elseif answer ~= folders[path] or panel.old[path] then
      -- The first rows of a folder that opens are not a change.
      panel.list.quiet = panel.opening[path]
      folders[path], panel.old[path], panel.opening[path] = answer, nil, nil
      panel.children[path] = rows_of(answer)
      populate()
      panel.list.quiet = nil
      sync_folders()
    end
  end

  -- Whether a folder on screen is being read, and when the last read ended.
  local function reading()
    local busy, ended = app.readers ~= nil and app.readers.folder ~= nil, 0
    for path in pairs(panel.observed) do
      local state = ui.read_state(app, "folder:" .. path)
      if state then busy, ended = busy or state.reading, math.max(ended, state.ended or 0) end
    end
    return busy, ended
  end

  -- Read what is on screen again. Keys and frames go on meanwhile.
  local function refresh(quiet)
    if held() then
      panel.again = not quiet and "asked" or panel.again or true
      return
    end
    local asked = not quiet or panel.again == "asked"
    panel.again = nil
    -- What was held back until now takes no request before it goes on.
    sync_folders(asked)
    for path in pairs(panel.observed) do
      if quiet then ui.refetch(app, "folder:" .. path, { quiet = true })
      else ui.queries(app.host):invalidate(key_of(at(panel.loc, path))) end
    end
  end
  -- A visit or a write has ended, so the folder on screen reads for itself again.
  local function resume_reads(quiet)
    sync_folders()
    if panel.again and not held() then refresh(quiet) end
  end

  -- Go to a folder, or to the one target(exec) finds. The current folder stays
  -- until the new one has answered. done(ok, loc) runs then, but not after a later
  -- choice. Without a loc, target did not find one.
  local function visit(target, select_path, done, follow)
    panel.visiting = { loc = type(target) == "table" and target or nil, follow = follow }
    app:effect("folder", function(exec)
      local loc, err, found, seen = target, nil, nil, nil
      if type(target) == "function" then loc, err = target(exec) end
      if loc then
        seen = { table = folders, answer = folders[loc.path] }
        found, err = read_folder(loc, exec)
      end
      panel.visiting = nil
      if found then
        -- The folder was open in the tree and answered there meanwhile. Which of
        -- the two is newer is not known, so one more read settles it.
        panel.again = seen.table == folders and folders[loc.path] ~= seen.answer
        err = show_listing(found)
        resume_reads(true)
        if select_path then panel.list:select_id(select_path) end
      elseif loc and same(loc, panel.loc) then listing_failed(err) end
      if err then app:notify(err, "warning") end
      if done then done(found ~= nil, loc) end
      if found then return end
      resume_reads()
      if panel.on_stay then panel.on_stay() end
    end)
    sync_folders()
  end

  -- Show a folder that a dialog has read.
  local function arrive(found)
    app:cancel_named("folder")
    panel.visiting, panel.again = nil, nil
    return show_listing(found)
  end

  -- The listing after a write is part of the write and runs on its exec.
  -- A folder that opened meanwhile stays, whatever the answer says. When that is
  -- the same folder again, neither answer is known to be the newer one.
  local function load(exec)
    local loc, shown = panel.loc, panel.shown
    panel.writing = { loc = loc, thread = coroutine.running() }
    sync_folders()
    local found, err = read_folder(loc, exec)
    panel.writing = nil
    if panel.shown ~= shown then
      panel.again, err = panel.again or same(panel.loc, loc), nil
    elseif found then err = show_listing(found)
    else
      listing_failed(err)
    end
    resume_reads(true)
    return err
  end

  -- Say where the file went: the preview or editor opens in another pane.
  local function open_pane(action, loc, entry)
    local ok, err = opts.open(action, loc, entry)
    if err then
      app:notify(err, "error")
    else
      local name = ui.display(entry and entry.name or loc.path:match("[^/]+$") or loc.path)
      local doing = action == "edit" and "Editing " or action == "info" and "Properties" + G.sep + "" or "Previewing "
      app:notify(doing .. name .. " " .. G.arrow_right, "success")
    end
    return ok, err
  end

  local function open_entry(entry)
    if entry.is_dir then
      visit(at(panel.loc, entry.path), nil, function(ok) if ok then app:end_source() end end)
      return true
    end
    return open_pane("preview", at(panel.loc, entry.path), entry)
  end

  local function item_label(entry, recursive)
    local name = entry.name
    if recursive then
      local root = panel.loc.path:gsub("/$", "")
      name = entry.path:sub(#root + 2)
    end
    local style = ui.file_style{ file = not entry.is_dir, name = entry.name }
    local badge = panel.badge and panel.badge(entry)
    local detail = not entry.is_dir and entry.size and ui.file_size(entry.size) or nil
    local old = not recursive and panel.old[entry.path] and { G.alert + "Not up to date", "warning" } or nil
    if not recursive and (panel.list.width or panel.header_width or 0) >= 80 then
      local when, due = ui.timestamp(entry.mtime, { now = panel.now, days = true, width = 10 })
      if due and (not panel.next_age or due < panel.next_age) then panel.next_age = due end
      detail = detail or ""
      -- 1000.1 to 1023.9 of a unit needs one cell more than the column.
      local spans = { old or { detail, "muted", width = math.max(9, ui.width(detail)), align = "right" }, "  " }
      for _, span in ipairs(ui.file_mode(entry.mode or "          ")) do spans[#spans + 1] = span end
      spans[#spans + 1] = { when, "muted", width = 12, align = "right" }
      detail = spans
    end
    return {
      label = name .. (entry.is_dir and "/" or "") .. (entry.kind == "link" and " " .. G.arrow_ne or ""),
      icon = opts.icons ~= false and style.icon or nil, icon_style = style.color,
      badge = badge or (panel.branch and panel.branch() and " "),
      detail = detail or old and { old },
      style = entry.is_dir and "accent" or nil,
    }
  end

  panel.list = ui.tree{
    search_branches = true,
    multiple = true, compact_marks = true, range_select = true,
    id_of = function(e) return e.path end, search_text = function(e) return e.name end,
    format = function(e) return item_label(e) end,
    on_expand = function(_, e)
      if panel.children[e.path] or panel.opening[e.path] then return end
      -- Its rows appear when they arrive. A later fold or refresh stays valid.
      panel.opening[e.path] = true
      sync_folders()
    end,
    on_open = function(_, e) open_entry(e) end,
    on_toggle = function(_, e, marked) panel.marks[e.path] = marked and e or nil end,
    on_marks_changed = publish_marks,
  }
  -- New or modified entries glow once after a refresh (ui.motion.glow).
  panel.list.highlight_changes = function(e)
    return (e.kind or "") .. ":" .. tostring(e.size) .. ":" .. tostring(e.mtime) .. ":" .. (e.mode or "")
  end
  -- Populate open folders from fresh directory reads, without holding onto
  -- old file entries or their handlers. The Git tab may be in front.
  if opts.restored then
    local saved = opts.restored
    for _, order in ipairs(sorts) do if order.label == saved.order then panel.order = order end end
    for i, item in ipairs(saved.history or {}) do panel.history[i] = item end
    if saved.position then
      -- Each of these is read once the folder around it lists it.
      local open = {}
      for path, folded in pairs(saved.position.folds or {}) do open[path] = not folded or nil end
      panel.restoring, saved.position.partial = { folders = open, position = saved.position }, true
      panel.list:restore_position(saved.position)
    end
    opts.restored = nil
  end
  function panel.list:selected_items()
    local items = {}
    for _, e in pairs(panel.marks) do items[#items + 1] = e end
    sort_entries(items, panel.order)
    return items
  end
  function panel.list:source_results(options)
    options.format = function(e) return item_label(e, true) end
    return ui.list(options)
  end
  panel.list.source_search = {
    open_label = function(e) return e.is_dir and "Open folder here" or "View file" end,
    title = "Find recursively", placeholder = "Search",
    copy = function(e) return fs.format(at(panel.loc, e.path)) end,
    open = open_entry,
    -- What was found in one folder is of no use in another.
    scope = function() return { panel.loc.host or "", panel.loc.path, panel.hidden and true or false } end,
    moved = "Files shows another folder now",
    fetch = function(exec, query)
      local rows, err = fs.search(panel.loc, query, panel.hidden, exec)
      return rows and { items = rows }, err
    end,
  }
  -- Shorten a path from the middle, keeping its root and its last folders.
  local function fit_path(path, room)
    if ui.width(path) <= room then return path end
    local head = path:match("^(/?[^/]*/)") or ""
    if room < 10 or room - ui.width(head) < 7 then return ui.fit_tail(path, room) end
    return head .. ui.fit_tail(path:sub(#head + 1), room - ui.width(head))
  end

  -- Host, path, branch. The path gives up space first, then the branch goes
  -- whole; no segment is clipped mid-word.
  panel.header = ui.status{ icons = opts.icons, segments = function()
    -- The shared route badge says how Files works here: Local, SSH → host
    -- (commands sent from this machine) or Rex → host (a bundled viewer).
    local w = panel.header_width or 80
    local place = ui.host and (panel.loc.host and ui.host.remote_place(panel.loc.host) or ui.host.here())
    local badge = place and ui.host.segment(place, math.max(w, ui.host.badge_min), opts.icons)
      or { text = panel.loc.host or "Local",
        icon = ui.glyph(panel.loc.host and "host" or "local", opts.icons == false and "unicode" or nil) }
    local host = badge.text
    local branch = not ui.compact() and panel.branch and panel.branch() or nil
    local chrome = opts.icons == false and 2 or 4
    local room = w - ui.width(host) - chrome - 4
    local branch_cells = branch and branch ~= "" and ui.width(branch) + chrome + 1 or 0
    if room - branch_cells < 12 then branch, branch_cells = nil, 0 end
    return {
      badge,
      { text = fit_path(panel.loc.path, math.max(4, room - branch_cells)) },
      { text = branch, icon = ui.glyph("branch", opts.icons == false and "unicode" or nil) },
    }
  end }

  local function location_label(item)
    if not item.loc then return item end
    return { label = (item.loc.host or "Local") + G.sep + ui.display(item.loc.path), detail = item.detail }
  end

  local function picker(title, items, picked, index)
    local list = ui.list{
      items = items, index = index, open_on_click = true, format = location_label,
      search_text = function(item) return item.label .. " " .. (item.detail or "") end,
      on_open = function(_, item) app:pop() picked(item) end,
    }
    app:push(ui.app{
      body = ui.column{ ui.status{ left = {{title, "title"}} }, ui.rule(), list },
      focus = list, search = list,
      hints = { { tostring(G.key_enter), "Choose", "success", action = "open" }, { "Esc", "Back", "muted", action = "quit" } },
    })
  end

  -- A manager without a store keeps its bookmarks for itself.
  local kept = {}
  local places = opts.places or {
    read = function()
      local items = {}
      for i, item in ipairs(kept) do items[i] = item end
      return items
    end,
    set = function(loc, saved)
      for i, item in ipairs(kept) do if same(item.loc, loc) then table.remove(kept, i) break end end
      if saved then kept[#kept + 1] = { label = fs.format(loc), loc = loc } end
      return true
    end,
  }
  local function show_hotlist()
    local page, wanted
    local list = ui.list{
      items = {}, format = location_label, open_on_click = true,
      on_open = function(_, item)
        page:effect("visit", function(exec)
          local found, err = read_folder(item.loc, exec)
          if not found then return page:notify(err, "warning") end
          app:pop()
          err = arrive(found)
          if err then app:notify(err, "warning") end
        end)
      end,
    }
    local function find(loc)
      for _, item in ipairs(list.items) do if same(item.loc, loc) then return item end end
    end
    local function choose(loc)
      local item = loc and find(loc)
      if item then list:select_id(item) end
      return item ~= nil and item ~= false
    end
    page = ui.app{
      host = app.host,
      body = ui.column{ ui.status{ left = {{"Directory hotlist", "title"}} }, ui.rule(), list },
      focus = list, search = list, keys = { F2 = "add", F8 = "forget" },
      hints = {
        { "F2", "Add bookmark", "accent", action = "add" }, { "F8", "Forget bookmark", "warning", action = "forget" },
        { tostring(G.key_enter), "Visit", "success", action = "open" }, { "Esc", "Back", "muted", action = "quit" },
      },
      on_key = function(self, key)
        if key ~= "add" and key ~= "forget" then return false end
        local adding, selected = key == "add", list:current()
        local loc = adding and panel.loc or selected and selected.loc
        if loc then
          self.saving:run{ loc = at(loc, loc.path), saved = adding, known = adding and find(loc) ~= nil,
            query = list.query }
        end
        return true
      end,
    }
    -- The list shows what is saved. Changes run in the order they were asked for,
    -- also over a dialog that was opened again, and each one reads the list again.
    page.saving = page:mutation{
      scope = "files bookmarks", closing = "Saving the bookmarks…", invalidates = { { "files", "bookmarks" } },
      run = function(exec, change) return places.set(change.loc, change.saved, exec) end,
      on_success = function(_, change)
        if not change.saved then return end
        if list.query == change.query then list:filter("") end
        wanted = not choose(change.loc) and change.loc or nil
        if change.known then page:notify("Already in the hotlist", "warning") end
      end,
    }
    local function show(saved, result)
      if saved then
        local selected = wanted or (list:current() or {}).loc
        list.empty = "Press F2 to save this directory"
        list:set_items(saved)
        if choose(selected) then wanted = nil end
      end
      if result.error then
        if not saved then list.empty = "Bookmarks unavailable" end
        page:notify(result.error, "warning")
      end
    end
    -- What was read last time shows until the answer is there. Another pane may
    -- have changed them a moment ago, so each dialog asks.
    page:observe("bookmarks", { key = { "files", "bookmarks" }, keep = 3600, fetch = places.read }, show)
    ui.refetch(page, "bookmarks")
    local known = page:observed("bookmarks")
    if known.data then show(known.data, {}) end
    app:push(page)
  end

  -- Keep a prompt open on validation or navigation failure. The following
  -- callback runs after dismissal so it can push a confirmation or result page.
  -- Name and path prompts are compact cards over the listing, like Delete.
  local function completion(base, peers, directories)
    local hosts = {}
    for _, item in ipairs(panel.history) do hosts[#hosts + 1] = item.loc.host end
    for _, item in ipairs(peers or {}) do hosts[#hosts + 1] = item.loc.host end
    return ui.path_completion{ base = base, hosts = hosts, where = fs.where, directories = directories }
  end

  local function prompt(title, initial, label, validate, accepted, help, options)
    options = options or {}
    app:prompt{ title = title, value = initial, label = label, placeholder = options.placeholder,
      validate = not options.read and validate or nil, read = options.read and validate or nil,
      accepted = accepted, help = help, verb = options.verb or "&Review",
      complete = options.base and completion(options.base, options.panes, options.directories) }
  end

  local function open_files(loc, focus)
    if not panes then app:notify("Files pane registry unavailable", "warning") return end
    local id, err = panes.open(loc, focus)
    if not id then app:notify(err or "Could not open the Files pane", "warning") end
    return id
  end

  -- A picker or confirmation may stay open while another pane navigates. found is
  -- the destination when it has just been looked up. Returns it as it is now, or
  -- nil and the reason why it cannot be used.
  local function current_target(source, destination, exec, found)
    local moved = "Source directory changed. Choose the Files pane again."
    if not same(panel.loc, source.loc) then return nil, moved end
    if destination.custom then return destination end
    local target, err = found, nil
    if not target then target, err = panes.get(destination.id, exec) end
    if not target then return nil, err or "The selected Files pane is unavailable" end
    if target.id ~= destination.id or not same(target.loc, destination.loc) then
      return nil, "The selected Files pane changed directory. Choose a pane again."
    end
    if not same(panel.loc, source.loc) then return nil, moved end
    return target
  end

  local function snapshot_target(target)
    local copy = {}
    for key, value in pairs(target) do copy[key] = value end
    copy.loc = at(target.loc, target.loc.path)
    return copy
  end

  -- The native split can return before its viewer has read the directory over SSH.
  -- Looks twice a second, one look at a time. ready(destination, exec, close, found)
  -- goes on.
  local function await_directory(id, loc, ready)
    local destination, problem = { id = id, loc = loc }, nil
    local page
    local function cancel()
      app:pop()
      app:notify("Cancelled" + G.sep + "New Files pane stays open", "info")
    end
    local function look(delay)
      page:effect("look", function(exec)
        local found, err = panes.get(id, exec)
        problem = err
        if found then return ready(destination, exec, function() app:pop() end, found) end
        look(0.5)
        return false
      end, { delay = delay })
    end
    local deadline = os.time() + 60
    page = ui.app{
      host = app.host,
      body = ui.column{
        ui.status{ left = {{"Opening Files pane", "title"}} },
        ui.label{ text = fs.format(loc) },
        ui.row{ height = 1, ui.button{ label = "&Cancel", on_press = cancel } },
      },
      hints = { { "Esc", "Cancel", "muted", action = "quit" } },
      on_key = function(_, key) if key == "quit" then cancel() return true end end,
      on_tick = function(_, now)
        if now < deadline then return false end
        app:pop()
        app:notify(problem or "The new Files pane did not publish its directory", "warning")
        return true
      end,
    }
    app:push(page)
    look()
  end

  local function choose_pane(title, picked, focus_new, enter_path)
    if not panes then app:notify("Files pane registry unavailable", "warning") return end
    local source = { id = panes.id, label = panes.label or "Files", loc = at(panel.loc, panel.loc.path) }
    -- Preserve the exact ID and location the user saw, including when the
    -- registry updates its own target records in place while a dialog is open.
    local function load_panes(exec)
      local targets, err, own = panes.list(exec, true)
      if not targets then return nil, err or "Could not list Files panes" end
      local choices = {}
      for i, target in ipairs(targets) do choices[i] = snapshot_target(target) end
      return { panes = choices, own = own }
    end
    local function select_target(destination, exec, close, found)
      local target, why = current_target(source, destination, exec, found)
      close()
      if not target then return app:notify(why, "warning") end
      picked({ source = source, destination = snapshot_target(target) })
    end
    transfer_ui.pick(app, title, load_panes, function(destination, exec, close, own)
      source.label = own and own.label or source.label
      return select_target(destination, exec, close)
    end, function(choices)
      if enter_path then
        return enter_path({ source = source, destination = { custom = true, loc = source.loc } }, choices)
      end
      local function directory(exec, value)
        local loc, parse_error = fs.parse(value, source.loc, exec)
        if not loc then return nil, parse_error end
        local entries, read_error, resolved = fs.list(loc, exec)
        if not entries then return nil, read_error or "Cannot read directory" end
        return resolved or loc
      end
      prompt(title, "", "Destination directory", directory, function(loc)
        local id = open_files(loc, focus_new == true)
        if id and not focus_new then await_directory(id, loc, select_target) end
      end, { { icon = tostring(G.arrow_ne), label = "From", value = fs.format(source.loc) } },
        { base = source.loc, directories = true, panes = choices, placeholder = "Path or ssh://host/path",
          read = true, verb = "&Open pane" })
    end, enter_path and "E&nter path" or nil)
  end

  local function refresh_after_write(jobs, method, work)
    local errors = {}
    -- A viewer that is shutting down shows nothing more.
    local err = not work.finishing and load(work.exec) or nil
    if err then errors[#errors + 1] = fs.format(panel.loc) + G.sep + err end
    if not panes then return errors end
    local targets, list_error = panes.list(work.exec)
    if not targets then
      errors[#errors + 1] = list_error or "Could not list Files panes for refresh"
      return errors
    end
    local touched = {}
    local function changed(loc)
      local dir = parent(loc)
      while true do
        touched[fs.format(dir)] = true
        if dir.path == "/" then break end
        dir = parent(dir)
      end
    end
    for _, job in ipairs(jobs) do
      if job.to then changed(job.to) end
      if not job.to or method == "move" then changed(job.from) end
    end
    for _, target in ipairs(targets) do
      if touched[fs.format(target.loc)] then
        local ok, failure = panes.notify(target.id, "refresh", panel.loc, target.loc)
        if not ok then errors[#errors + 1] = failure or "Could not refresh " .. target.label end
      end
    end
    return errors
  end

  -- Marks what differs from the folder of another pane. told: the other pane asks
  -- for it, and expected is the number of marks it saw here. Otherwise this pane
  -- asks, and expected is what it saw there. Returns false when it has to start
  -- over, and true after that if Rex did not answer.
  local function compare(other_id, other, expected, exec, told)
    local loc, count, shown = at(panel.loc, panel.loc.path), mark_count(), panel.shown
    local covered = panel.covered
    if told and count ~= expected then
      app:notify("Marks changed. Compare again.", "warning")
      return true
    end
    local found, err = read_folder(loc, exec)
    if not found then
      app:notify(fs.format(loc) + G.sep + (err or "Cannot compare directory"), "warning")
      return true
    end
    local theirs, failure = fs.list(other, exec)
    if not theirs then
      app:notify(fs.format(other) + G.sep + (failure or "Cannot compare directory"), "warning")
      return true
    end
    local current, problem, gone = panes.get(other_id, exec)
    -- Decide here, after the last wait, and not on answers from before a dialog.
    if panel.covered ~= covered then return false end
    if not current and not gone then
      if told then return false, true end
      app:notify(problem or "Could not read the selected Files pane", "warning")
      return true
    end
    if not current or current.id ~= other_id or not same(current.loc, other) or not same(panel.loc, loc) then
      if not told then app:notify("The selected Files pane changed. Choose a pane again.", "warning") end
      return true
    end
    if mark_count() ~= count or not told and (current.marks or 0) ~= expected then
      app:notify("Marks changed. Compare again.", "warning")
      return true
    end
    local neighbors = {}
    for _, entry in ipairs(theirs) do neighbors[entry.name] = entry end
    -- Rows that a refresh has brought meanwhile are newer.
    local warning = panel.shown == shown and show_listing(found) or nil
    count = 0
    panel.marks, panel.list.marked = {}, {}
    for _, row in ipairs(panel.list.rows) do
      local e = row.item
      local match = neighbors[e.name]
      if not e.parent_id and (not match or e.kind ~= match.kind or e.size ~= match.size or e.mtime ~= match.mtime) then
        panel.marks[e.path], panel.list.marked[e.path] = e, true
        count = count + 1
      end
    end
    publish_marks()
    if not told then
      local ok, refused = panes.notify(other_id, "compare", loc, other, expected)
      if not ok then warning = refused or "Could not notify the selected Files pane" end
    end
    app:notify(warning or ("Differences marked" + G.sep + "%d" + G.sep + "Metadata only"):format(count), "info")
    return true
  end

  -- Handles an event of another pane. Returns the same as compare, and third
  -- whether nothing on screen changed.
  local function take_event(event, exec)
    if event.kind == "refresh" then
      refresh()
      return true
    end
    -- Either pane may have navigated while this request waited in the queue.
    if not same(panel.loc, event.to) then return true, nil, true end
    local covered = panel.covered
    local sender, _, gone = panes.get(event.source_id, exec)
    if panel.covered ~= covered then return false end
    if not sender then return gone == true, not gone, true end
    if sender.id ~= event.source_id or not same(sender.loc, event.from) then return true, nil, true end
    return compare(event.source_id, event.from, event.marks or 0, exec, true)
  end
  -- Does what other panes ask for, one after the other. What has to start over
  -- keeps its file, and the later ones stay behind it.
  local function take_events(exec)
    local changed = false
    for _, event in ipairs(panes.events(exec) or {}) do
      local handled, pause, quiet = take_event(event, exec)
      if not handled then
        panes.later(pause)
        break
      end
      panes.done(event)
      changed = changed or not quiet
    end
    return changed
  end
  local function poll_panes()
    if not panes or #app.pages > 0 or app.readers and app.readers["pane-events"] or not panes.waiting() then return end
    app:effect("pane-events", take_events)
  end

  local function clear_marks(path, recursive)
    panel.marks[path] = nil
    if recursive then
      local prefix = path .. "/"
      for marked in pairs(panel.marks) do
        if marked:sub(1, #prefix) == prefix then panel.marks[marked] = nil end
      end
    end
  end

  local kinds = { file = "a file", directory = "a folder", link = "a symbolic link" }
  local steps = { move = "Moving", copy = "Copying", remove = "Deleting", replace = "Replacing", chmod = "Changing",
    extract = "Extracting", mkdir = "Creating", touch = "Creating", symlink = "Creating" }
  local results = { move = "moved", copy = "copied", remove = "deleted", replace = "replaced", chmod = "changed",
    extract = "extracted", mkdir = "created", touch = "created", symlink = "created" }

  -- Looks at the items that a write changes or removes, and binds the write to
  -- what the question then shows. Something else at that path later is refused.
  local function look_at(jobs, method)
    local side = method == "replace" and "to" or "from"
    return function(exec)
      local locs, reason, usable = {}, nil, false
      for i, job in ipairs(jobs) do locs[i] = job[side] end
      local found, err = fs.identify(locs, exec)
      if not found then return nil, err or "Could not check the items" end
      for i, job in ipairs(jobs) do
        local now, was = found[i], side == "from" and job.entry or nil
        job.now, job.problem, job.changed, job.replaces = now, now.problem, nil, side == "to"
        if now.missing then job.problem = side == "to" and "Nothing to replace there" or "No longer exists"
        elseif not job.problem and side == "to" and now.kind ~= "file" and now.kind ~= "link" then
          job.problem = "Not a regular file or symbolic link"
        elseif not job.problem and was and was.kind ~= now.kind then
          job.problem = "Is now " .. (kinds[now.kind] or "a special file")
        end
        if job.problem then
          reason = reason or job[side].path:match("[^/]+$") + G.sep + job.problem
        else
          usable, job[side].identity = true, now.identity
          job.changed = was and (was.mode ~= now.mode
            or now.kind ~= "directory" and (was.size ~= now.size or was.mtime ~= now.mtime)) or nil
        end
      end
      if not usable then return nil, reason end
      return true
    end
  end

  -- What the look found: a problem, or size and time as they are now.
  local function present(job)
    if job.problem then return job.problem, "warning" end
    if not job.now then return nil end
    local text = (ui.timestamp(job.now.mtime, { days = true, width = 10 }))
    if job.now.kind == "file" then text = ui.file_size(job.now.size) + G.sep + text end
    if job.changed then return "Changed" + G.sep + text, "warning" end
    if job.replaces then return "Replaces " .. text, "muted" end
    return text, "muted"
  end

  -- Snapshot the exact source and destination of every item in the question.
  -- Only successful items lose their marks, so a retry targets the remainder.
  local function confirm_jobs(title, method, jobs, select_after, transfer, progress)
    local source = transfer and transfer.source.loc or at(panel.loc, panel.loc.path)
    local function execute(work)
      if transfer then
        local target, why = current_target(transfer.source, transfer.destination, work.exec)
        if not target then return "Destination unavailable or changed. Choose again.", { why } end
      elseif not same(panel.loc, source) then
        return nil, "Files shows another folder now. Close this and ask again."
      end
      local errors, completed, unsure, first_failed = {}, 0, 0, nil
      local function add(job, text)
        errors[#errors + 1] = fs.format(job.from) + G.sep + text
      end
      local step = steps[method] .. "  "
      for i, job in ipairs(jobs) do
        if work.cancelled then break end
        local name = ui.display(job.from.path:match("[^/]+$"))
        work:step(step .. name, i - 1, #jobs)
        local ok, err, state
        if job.problem then err = job.problem
        else ok, err, state = ops[method](job.from, job.mode or job.to, work) end
        if not ok and err == "Cancelled" and work.cancelled then break end
        work:step(step .. name, i, #jobs)
        work:log(name, not ok)
        if ok then
          completed = completed + 1
          -- Done, but something needs attention, such as a folder left behind.
          if err then add(job, err) end
          if method ~= "symlink" then
            clear_marks(job.from.path, job.directory and method ~= "chmod")
          end
        else
          first_failed = first_failed or job.from.path
          if state == "unsure" then unsure = unsure + 1 end
          if method == "copy" and err and err:find("already exists", 1, true) then
            err = err .. ". Use Copy As or Replace file in Ctrl+P Actions."
          end
          add(job, err or "Operation failed")
        end
      end
      local summary = ("%s" + G.sep + "%d of %d completed"):format(title, completed, #jobs)
      if work.cancelled then
        summary = "Cancelled" + G.sep + "" .. completed .. " of " .. #jobs .. " " .. results[method]
      end
      if unsure > 0 then summary = summary + G.sep + (unsure .. " not confirmed") end
      local refresh_errors = refresh_after_write(jobs, method, work)
      if first_failed or select_after then panel.list:select_id(first_failed or select_after) end
      for _, err in ipairs(refresh_errors) do errors[#errors + 1] = "Refresh" + G.sep + err end
      return summary, errors
    end
    if progress then return execute(progress) end
    local check = (method == "move" or method == "remove" or method == "replace" or method == "chmod")
      and look_at(jobs, method) or nil
    if transfer or method == "remove" then
      transfer_ui.confirm(app, { title = title, source = transfer and transfer.source or { loc = source },
        destination = transfer and transfer.destination, jobs = jobs, icons = opts.icons, check = check,
        note = check and present, members = method == "extract" and ops.members or nil }, execute)
      return
    end
    local count = #jobs .. (#jobs == 1 and " item" or " items")
    local question = { title .. " " .. count .. "?" }
    if method == "chmod" then question[1] = "Set mode " .. jobs[1].mode .. " on " .. count .. "?" end
    if method == "symlink" then question[1] = "Create this symbolic link?" end
    local verbs = { chmod = "Apply", symlink = "Create" }
    local function detail()
      local lines = {}
      for _, job in ipairs(jobs) do
        local line = ui.display(fs.format(job.from))
        if method == "chmod" then
          line = (job.now and job.now.mode or job.entry.mode) .. " " .. G.arrow_right + job.mode .. "  " .. line
        elseif method == "symlink" then
          lines[#lines + 1] = "New link  " .. ui.display(fs.format(job.to))
          line = "Target    " .. line
        elseif job.to then
          line = line .. "  " .. G.arrow_right .. "  " .. ui.display(fs.format(job.to))
        end
        lines[#lines + 1] = job.directory and "Directory" + G.sep + line or line
        local note, style = present(job)
        if note then lines[#lines + 1] = { { "  " .. note, style } } end
      end
      return lines
    end
    app:confirm(question, nil, { verb = verbs[method] or title, detail = detail(), run = execute,
      check = check and function(exec)
        local ok, reason = check(exec)
        if not ok then return nil, reason end
        return detail()
      end })
  end

  local function marked_or_current()
    local entries = panel.list:selected_items()
    if #entries == 0 then entries = { panel.list:current() } end
    if #entries == 0 then app:notify("Select or mark an item first", "warning") return nil end
    return entries
  end

  -- A recursive operation already includes every marked child of a real directory.
  local function recursive_selection()
    local entries = marked_or_current()
    if not entries then return end
    local directories, selected = {}, {}
    for _, e in ipairs(entries) do
      if e.is_dir then directories[e.path] = e end
    end
    for _, e in ipairs(entries) do
      local dir = parent(at(panel.loc, e.path))
      while dir.path ~= panel.loc.path and dir.path ~= "/" and not directories[dir.path] do
        dir = parent(dir)
      end
      local ancestor = directories[dir.path]
      if not ancestor then
        selected[#selected + 1] = e
      elseif ancestor.kind == "link" then
        app:notify("Select the symbolic link or the entries reached through it", "warning")
        return
      end
    end
    return selected
  end

  -- checked: the jobs of a prompt that has looked at the same entries.
  local function batch(method, title, transfer, work, entries, checked)
    entries = entries or recursive_selection()
    if not entries then return nil, "Select an item first" end
    local function reject(message)
      if not work then app:notify(message, "warning") end
      return nil, message
    end
    local jobs, names = {}, {}
    for i, e in ipairs(entries) do
      if transfer then
        if same(parent(at(panel.loc, e.path)), transfer.destination.loc) then
          return reject("Source and destination are the same directory. Choose another path or use Copy As.")
        elseif names[e.name] then
          return reject("Two marked items have the same destination name: " .. ui.display(e.name))
        end
        names[e.name] = true
      end
      if method == "replace" and e.kind ~= "file" and e.kind ~= "link" then
        app:notify("Choose regular files or symbolic links to replace", "warning")
        return
      end
      local known = checked and checked[i] or {}
      jobs[#jobs + 1] = { from = known.from or at(panel.loc, e.path), directory = e.kind == "directory", entry = e,
        problem = known.problem,
        to = transfer and child(transfer.destination.loc, e.name) or nil }
    end
    return confirm_jobs(title, method, jobs, nil, transfer, work)
  end

  local function transfer_to_directory(method, title, transfer, choices)
    local entries = recursive_selection()
    if not entries then return end
    local source, jobs = transfer.source, {}
    for i, e in ipairs(entries) do
      jobs[i] = { from = at(source.loc, e.path), directory = e.kind == "directory", entry = e }
    end
    transfer_ui.prompt(app, { move = method == "move", source = source, jobs = jobs, note = present,
      check = method == "move" and look_at(jobs, method) or nil,
      complete = completion(source.loc, choices, true) },
      function(work, text)
        local loc, err = fs.parse(text, source.loc, work.exec)
        if not loc then return nil, err end
        local listing, failure, resolved = fs.list(loc, work.exec)
        if work.cancelled then return title .. " cancelled" end
        if not listing then return nil, failure or "Cannot read directory" end
        transfer.destination.loc = resolved or loc
        return batch(method, title, transfer, work, entries, jobs)
      end)
  end

  local function permissions()
    local entries = marked_or_current()
    if not entries then return end
    local details = { "Enter a three- or four-digit Unix mode, for example 0640.", "" }
    for _, e in ipairs(entries) do
      details[#details + 1] = e.mode .. "  " .. ui.display(fs.format(at(panel.loc, e.path)))
    end
    prompt("Permissions" + G.sep + "" .. #entries .. " selected", "", "Octal mode", function(text)
      if not text:match("^[0-7][0-7][0-7][0-7]?$") then return nil, "Enter three or four octal digits (0–7)" end
      return text
    end, function(mode)
      local jobs = {}
      for i, e in ipairs(entries) do
        jobs[i] = { from = at(panel.loc, e.path), directory = e.kind == "directory", mode = mode, entry = e }
      end
      confirm_jobs("Permissions", "chmod", jobs)
    end, details, { placeholder = "0640" })
  end

  local function create_symlink()
    local entry = panel.list:current()
    if not entry then app:notify("Select a target for the link", "warning") return end
    local target = at(panel.loc, entry.path)
    local base, name = parent(target), entry.name .. ".link"
    prompt("Create symlink", fs.format(child(base, name)), "New link path", function(exec, text)
      local link, err = fs.parse(text, base, exec)
      if not link then return nil, err end
      if link.host ~= target.host then return nil, "Choose a link path on the target’s host" end
      if link.path == "/" or same(link, target) then return nil, "Choose a new name for the link" end
      return link
    end, function(link)
      confirm_jobs("Create symlink", "symlink", { { from = target, to = link } })
    end, { { label = "Target", value = fs.format(target) } }, { base = base, read = true })
  end

  local function copy_as(transfer, choices)
    local entries = marked_or_current()
    if not entries then return end
    -- After a partial batch, a single failed mark can be outside the filter.
    -- With multiple marks, the cursor picks which individual copy to rename.
    local e = #entries == 1 and entries[1] or panel.list:current()
    if not e then app:notify("Select the item to copy under a new name", "warning") return end
    local src, base = at(panel.loc, e.path), transfer.destination.loc
    local job = { from = src, directory = e.kind == "directory" }
    transfer_ui.prompt(app, { title = "Copy As", source = transfer.source, jobs = { job },
      value = fs.format(child(base, e.name)), complete = completion(base, choices) }, function(work, text)
      local dest, err = fs.parse(text, base, work.exec)
      if not dest then return nil, err end
      if dest.path == "/" or same(dest, src) then return nil, "Choose a new destination name" end
      job.to = dest
      return confirm_jobs("Copy", "copy", { job }, nil, transfer, work)
    end)
  end

  local function archive_prompt(transfer, extracting)
    local entries = recursive_selection()
    if not entries then return end
    local first = entries[1]
    if extracting and (#entries ~= 1 or first.is_dir or first.kind ~= "file" and first.kind ~= "link") then
      app:notify("Select a single archive file to extract", "warning")
      return
    end
    local sources = {}
    for i, e in ipairs(entries) do sources[i] = at(panel.loc, e.path) end
    local title, name
    if extracting then
      title = "Extract archive"
      name = first.name:match("^(.+)%.tar%.[^.]+$") or first.name:match("^(.+)%.[^.]+$") or first.name .. ".unpacked"
      if name == "." or name == ".." then name = first.name .. ".unpacked" end
    else
      title = "Create archive"
      name = (#entries == 1 and first.name or panel.loc.path:match("[^/]+$") or "archive") .. ".tar.gz"
    end
    local base = transfer.destination.loc
    local function validate(exec, text)
      local dest, err = fs.parse(text, base, exec)
      if not dest then return nil, err end
      if dest.path == "/" then return nil, "Enter a new destination name" end
      if not extracting and not dest.path:match("%.tar%.gz$") and not dest.path:match("%.tgz$") then
        return nil, "Use a .tar.gz or .tgz archive name"
      end
      return dest
    end
    prompt(title, fs.format(child(base, name)), "New destination", validate, function(dest)
      if extracting then
        confirm_jobs(title, "extract", { { from = sources[1], to = dest } }, nil, transfer)
        return
      end
      local jobs = {}
      for i, src in ipairs(sources) do
        jobs[i] = { from = src, to = dest, directory = entries[i].kind == "directory" }
      end
      transfer_ui.confirm(app, { title = "Archive", source = transfer.source, destination = transfer.destination,
        jobs = jobs, icons = opts.icons }, function(work)
        local target, why = current_target(transfer.source, transfer.destination, work.exec)
        if not target then return nil, why end
        work:step("Packing  " .. ui.display(dest.path:match("[^/]+$")), 0, 1)
        local ok, err, state = ops.archive(sources, dest, work)
        work:step("Packing  " .. ui.display(dest.path:match("[^/]+$")), 1, 1)
        if ok then
          for _, e in ipairs(entries) do clear_marks(e.path, e.kind == "directory") end
        end
        local errors = refresh_after_write({ { to = dest } }, "archive", work)
        if err and not (err == "Cancelled" and work.cancelled) then table.insert(errors, 1, err) end
        if ok then return "Created " .. ui.display(fs.format(dest)), errors end
        if #errors == 0 then return "Cancelled" + G.sep + "No archive created", errors end
        return state == "unsure" and "Create archive" + G.sep + "not confirmed" or "Create archive failed", errors
      end)
    end, extracting and "Enter a new directory for the extracted files." or "Enter a new .tar.gz or .tgz archive path.",
      { base = base, directories = extracting, read = true })
  end

  local function name_prompt(method, title, entry)
    -- The folder the dialog names, also when the pane moves on meanwhile.
    local current = entry or panel.list:current()
    local base = current and parent(at(panel.loc, current.path)) or panel.loc
    local function validate(name)
      if name == "" or name == "." or name == ".." or name:find("/", 1, true) then
        return nil, "Enter one file or directory name"
      end
      if entry and name == entry.name then return nil, "Enter a different name" end
      return child(base, name)
    end
    prompt(title, entry and entry.name or "", "Name", validate, function(dest)
      local job = entry and { from = at(panel.loc, entry.path), to = dest, entry = entry } or { from = dest }
      confirm_jobs(title, method, { job }, dest.path)
    end, { { label = "In", value = fs.format(base) }, entry and { label = "Current item", value = entry.name } or nil })
  end

  local keys = { [" "] = "mark", ["[2~"] = "mark", ["[57348u"] = "mark" }
  local hidden = prefs:bind(ui.checkbox{ label = "Show hidden files", footer_short = "Hidden", shortcut = "Ctrl+H",
    checked = panel.hidden, action = "hidden", on_change = function(_, checked)
      panel.hidden = checked
      populate()
      if app.source then app.source:schedule() end
    end })
  local view_hint = { "F3", "View", action = "preview", priority = 1 }
  local hints = {
    { tostring(G.key_enter), "Open", action = "open" },
    view_hint, ui.refresh_hint,
    { "F4", "Edit", action = "edit", priority = 1 },
    { "Ctrl+G", "Properties", short = "Info", action = "info" },
  }
  local shortcuts = { title = "Files" + G.sep + pane_label }
  local alt_keys = {}
  for _, c in ipairs(commands) do
    local key, action = c[1], c[3]
    if key:match("^F%d+$") then keys[key] = action end
    local alt = key:match("^Alt%+(%u)$")
    if alt then alt_keys[alt:lower()] = action end
    local ctrl = key:match("^Ctrl%+(%u)$")
    if ctrl then
      keys[string.char(ctrl:byte() - 64)] = action
      keys["[" .. ctrl:lower():byte() .. ";5u"] = action
    end
  end
  local aliases = { root = "Ctrl+Enter", mark = "Insert" }
  for _, name in ipairs(sections) do
    shortcuts[#shortcuts + 1] = { section = name }
    for _, c in ipairs(commands) do
      if section_of[c[3]] == name then shortcuts[#shortcuts + 1] = { c[1], c[4], short = c[2], alias = aliases[c[3]] } end
    end
  end
  shortcuts[#shortcuts + 1] = { "Ctrl+D", "Open details in a pane" }
  shortcuts[#shortcuts + 1] = { section = "Keys" }
  shortcuts[#shortcuts + 1] = { G.arrow_up .. " " .. G.arrow_down .. " / PgUp PgDn", "Move the selection" }
  shortcuts[#shortcuts + 1] = { G.arrow_left .. " / " .. G.arrow_right, "Fold / expand" }
  shortcuts[#shortcuts + 1] = { "Shift+" .. G.arrow_up .. G.arrow_down .. " / Shift+Click",
    "Extend marks with Shift and arrows, Home, End, Page Up, Page Down or click", short = "Mark range" }
  shortcuts[#shortcuts + 1] = { "Marks", "Hidden marks stay selected", short = "Hidden marks" }
  shortcuts[#shortcuts + 1] = { "Esc", "Clear marks or close Files" }

  local function view_entry(entry)
    if not entry then return app:notify("Select an item first", "warning") end
    open_pane(entry.is_dir and "info" or "preview", at(panel.loc, entry.path), entry)
  end

  panel.list.source_search.hints = { view_hint }
  function panel.list.source_search.on_key(source, key)
    if key == "preview" then view_entry(source:current())
    else return false end
    return true
  end

  -- The folder inside this one whose rows are old, and with it this entry.
  -- Its own row is news from the folder above, so that one stays usable.
  local function old_folder(entry)
    if not entry or not next(panel.old) then return end
    local dir = parent(at(panel.loc, entry.path))
    while dir.path ~= panel.loc.path and dir.path ~= "/" do
      if panel.old[dir.path] then return dir.path, panel.old[dir.path] end
      dir = parent(dir)
    end
  end
  -- One old row refuses the whole command, so nothing is left out unseen.
  local function out_of_date(key, entry)
    if not changes_files[key] then return end
    if panel.failed then return "This folder" end
    local entries = section_of[key] ~= "Create" and panel.list:selected_items() or {}
    if #entries == 0 then entries = { entry } end
    for _, item in ipairs(entries) do
      local path = old_folder(item)
      if path then return ui.display(path:match("[^/]+$")) .. "/" end
    end
  end

  local function handle(self, key, y)
    if key == "accelerator" then key = alt_keys[y] or key end
    local entry = panel.list:current()
    local old = out_of_date(key, entry)
    if old then
      self:notify(old .. " could not be read again. Refresh it before changing files.", "warning")
    elseif key == "quit" and self.readers and self.readers.compare then
      self:cancel_named("compare")
      self:notify("Compare cancelled", "info")
    elseif key == "quit" and next(panel.marks) then
      panel.marks, panel.list.marked, panel.list.mark_range = {}, {}, nil
      publish_marks()
    elseif key == "switch_pane" then
      choose_pane("Switch to Files pane", function(transfer)
        self:effect("focus", function(exec)
          local ok, err = panes.focus(transfer.destination.id, exec)
          if not ok then self:notify(err or "Could not focus the selected Files pane", "warning") end
        end)
      end, true)
    elseif key == "new_pane" then open_files(panel.loc, true)
    elseif key == "parent" or key == "backspace" then
      -- Pressed again before the answer, it goes up from the folder on its way.
      local going = visiting()
      local from = going and going.loc or panel.loc
      if from.path ~= "/" then visit(parent(from), from.path) end
    elseif key == "root" then
      if entry and entry.is_dir then open_entry(entry) else self:notify("Select a folder to use as root", "warning") end
    elseif key == "mark" then
      if panel.list:toggle() then panel.list:handle("down") end
    elseif key == "transfer_copy" or key == "replace" or key == "move" then
      local method = key == "transfer_copy" and "copy" or key
      local title = method:gsub("^%l", string.upper)
      local function enter_path(transfer, choices) transfer_to_directory(method, title, transfer, choices) end
      choose_pane(title .. " to Files pane", function(transfer) batch(method, title, transfer) end, nil,
        method ~= "replace" and enter_path or nil)
    elseif key == "copy_as" then choose_pane("Copy As to Files pane", copy_as, nil, copy_as)
    elseif key == "remove" then batch("remove", "Delete")
    elseif key == "chmod" then permissions()
    elseif key == "symlink" then create_symlink()
    elseif key == "compare" then
      choose_pane("Compare with Files pane", function(transfer)
        local dest, count = transfer.destination, mark_count()
        local function apply()
          if not same(panel.loc, transfer.source.loc) then
            return self:notify("Source directory changed. Choose the Files pane again.", "warning")
          end
          if mark_count() ~= count then self:notify("Marks changed. Compare again.", "warning") return end
          self:notify("Comparing…", "info")
          self:effect("compare", function(exec)
            if not compare(dest.id, dest.loc, dest.marks or 0, exec) then
              self:notify("Not compared, because something else was opened. Compare again.", "warning")
            end
          end)
        end
        if count + (dest.marks or 0) == 0 then apply() return end
        self:confirm({ ("Replace marks? Here %d" + G.sep + "There %d"):format(count, dest.marks or 0),
          fs.format(dest.loc), "Mark visible differences by type, size and modification time only." },
          apply, { verb = "Compare", danger = true })
      end)
    elseif key == "hotlist" then show_hotlist()
    elseif key == "archive" or key == "extract" then
      choose_pane(key == "extract" and "Extract to Files pane" or "Create archive in Files pane",
        function(transfer) archive_prompt(transfer, key == "extract") end)
    elseif key == "mkdir" then name_prompt("mkdir", "New folder")
    elseif key == "touch" then name_prompt("touch", "New file")
    elseif key == "rename" then
      if entry then name_prompt("move", "Rename", entry) else self:notify("Select an item to rename", "warning") end
    elseif key == "path" then
      prompt("Open directory", fs.format(panel.loc), "Directory", function(exec, value)
        local loc, err = fs.parse(value, panel.loc, exec)
        if not loc then return nil, err end
        return read_folder(loc, exec)
      end, function(found)
        local err = arrive(found)
        if err then self:notify(err, "warning") end
      end, { { icon = tostring(G.arrow_ne), label = "From", value = fs.format(panel.loc) },
        "Use file:/// for local paths or ssh://host/ for SSH." },
        { base = panel.loc, directories = true, read = true, verb = "&Open", placeholder = "Path or ssh://host/path" })
    elseif key == "history" then
      picker("Directory history", panel.history, function(item) visit(item.loc) end)
    elseif key == "sort" then
      local index
      for i, order in ipairs(sorts) do if panel.order == order then index = i end end
      picker("Sort directories and files", sorts, function(order) panel.order = order populate() end, index)
    elseif key == "preview" then view_entry(entry)
    elseif key == "edit" or key == "info" then
      if not entry then self:notify("Select an item first", "warning")
      elseif key == "edit" and entry.is_dir then self:notify("Select a file to edit", "warning")
      else open_pane(key, at(panel.loc, entry.path), entry) end
    elseif key == "find" then self:handle("text", "/")
    else return false end
    return true
  end

  local summary = ui.summary()
  app = ui.app{
    host = opts.host,
    compact_max = 50, navigation_hints = false, footer_order = M.footer_order(ui),
    body = ui.column{ panel.header, panel.list, summary },
    option_strip = ui.option_strip{ hidden },
    on_details = function(_, entry) open_pane("info", at(panel.loc, entry.path), entry) end,
    keys = keys, focus = panel.list, search = panel.list, copy_label = "Copy path",
    hints = hints, shortcuts = shortcuts, icons = opts.icons,
    palette_title = "Actions" + G.sep + "Files",
    actions = function()
      local out = {}
      if panel.resume and not panel.following then
        out[1] = { label = "Resume following", section = "Navigate", run = panel.resume }
      end
      for _, name in ipairs(sections) do
        for _, c in ipairs(commands) do
          local key, label, action = c[1], c[2], c[3]
          if section_of[action] == name then
            local icon = opts.icons ~= false and tostring(ui.glyphs[c[5]]) or nil
            out[#out + 1] = { label = label, key = key, action = action, icon = icon, section = name }
          end
        end
      end
      return out
    end,
    before_frame = function(_, w)
      panel.header_width, panel.now, panel.next_age = w, os.time(), nil
    end,
    on_key = handle,
    on_tick = function(_, now)
      if panel.holding and not held() then resume_reads(true) end
      poll_panes()
      return (panel.next_age ~= nil and (now or os.time()) >= panel.next_age)
    end,
    -- Check the directory watcher about five times a second; the scheduler
    -- backs off when idle or hidden. Re-list in place when something changed.
    auto_refresh = opts.watch and { every = 0.1, run = function(self)
      local busy = self.source or #self.pages > 0 or panel.list.query ~= ""
      if busy then return false end
      local paths = { panel.loc.path }
      for path in pairs(panel.children) do paths[#paths + 1] = path end
      table.sort(paths, function(a, b) return #a < #b or (#a == #b and a < b) end)
      local clock = os.clock()
      opts.watch:set(panel.loc.host, paths, clock)
      local mode = self.refresh_state and self.refresh_state.mode
      -- Big directories are checked less often, and a re-list waits at least
      -- ten times as long as the last one took, so a busy folder such as
      -- /tmp cannot keep the pane re-listing.
      local big = #(panel.entries or {}) > 2000
      local every = mode == "hidden" and 30 or mode == "idle" and 10 or (big and 8 or 2)
      local changed = opts.watch:poll(clock, every)
      if changed then panel.watch_pending = changed end
      local busy_reading, last = reading()
      if busy_reading then return false end
      if panel.watch_started then
        -- A big folder that keeps changing (/tmp) re-lists at most every 30 s or
        -- more; Ctrl+R still reads it at once.
        local entries, ended = #(panel.entries or {}), math.max(panel.watch_started, last)
        local rest = math.max(1, 10 * (ended - panel.watch_started),
          entries > 2000 and math.max(30, entries / 200) or 0)
        panel.watch_rest, panel.watch_started = ended + rest, nil
        opts.watch:hold(panel.watch_rest)
      end
      if not panel.watch_pending or held() or (panel.watch_rest and clock < panel.watch_rest) then return false end
      changed, panel.watch_pending = panel.watch_pending, nil
      panel.watch_started = clock
      refresh(true)
      if panel.on_watch then panel.on_watch(changed) end
      return false
    end } or nil,
    on_refresh = function(_, reason)
      -- The page reads its queries again itself when a key asks.
      local paused = held()
      for _, state in pairs(panel.observed) do paused = paused or state == "paused" end
      if reason ~= "manual" or paused then refresh() end
    end,
    selection_value = function()
      local e = panel.list:current()
      if e then return fs.format(at(panel.loc, e.path)) end
    end,
    on_layout = function(self, w, h)
      summary.hidden = h < 3 or self.source ~= nil
      if summary.hidden then return end
      -- Before the first listing arrives (it loads in the background) there are no counts yet.
      local shown = panel.visible_roots or 0
      if panel.list.query ~= "" then
        shown = 0
        for _, row in ipairs(panel.list.rows) do
          if not row.item.parent_id then shown = shown + 1 end
        end
      end
      local left
      local going = visiting()
      local here_old, why = old_folder(panel.list:current())
      if going and going.loc and going.loc.host and panel.counts then
        left = { { "Reading " .. fs.format(going.loc) .. "…", "muted" } }
      elseif panel.failed and panel.counts then
        left = { { G.alert + "Not up to date" + G.sep + ui.display(panel.failed), "warning" } }
      elseif here_old then
        local name = ui.display(here_old:match("[^/]+$"))
        left = { { (G.alert + name) .. ("/ not up to date" + G.sep + ui.display(why)), "warning" } }
      elseif panel.counts then
        local metrics = directory_metrics(panel.counts, shown)
        left = ui.metric_spans(metrics, w, opts.icons)
      else
        left = { { reading() and "Reading " .. fs.format(panel.loc) .. "…" or "Directory unavailable", "muted" } }
      end
      local entry = panel.list:current()
      local right = {}
      if next(panel.marks) then
        local marked = totals(ui, panel.marks)
        local count, unseen = marked.total, marked.total
        for _, row in ipairs(panel.list.rows) do
          if panel.marks[row.item.path] then unseen = unseen - 1 end
        end
        right = { { G.check + count .. " marked" .. (unseen > 0 and " " .. G.sep + unseen .. " hidden" or ""), "warning" },
          { marked.files > 0 and " " .. G.sep + marked.size .. " in files" or "", "muted" } }
      elseif entry then
        right = ui.file_summary(entry, w, opts.icons)
      end
      summary:set(w, h, left, right)
    end,
  }
  -- The first location is read in the background: the pane draws at once with
  -- "Loading…" under its headings, even when the directory is large or remote.
  -- files_reveal opens at a file's directory and has the file selected.
  panel.list.received, panel.list.loading, panel.reveal = nil, true, opts.select
  sync_folders()
  -- Re-root from outside (the work pane moved to another machine).
  panel.visit, panel.going = visit, visiting
  -- This page stands still under another one and while another tab is shown.
  -- What it had asked for by then is old when it goes on.
  function panel.cover() panel.covered = (panel.covered or 0) + 1 end
  local push = app.push
  function app:push(page)
    panel.cover()
    return push(self, page)
  end
  return app, panel
end

return M
