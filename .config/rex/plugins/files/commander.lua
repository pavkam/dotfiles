-- Each native Rex pane owns one listing. Only locations and notifications cross panes.
local M = {}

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

local sorts = {
  { label = "Name · A to Z" }, { label = "Name · Z to A", reverse = true },
  { label = "Size · largest first", field = "size", reverse = true },
  { label = "Size · smallest first", field = "size" },
  { label = "Modified · newest first", field = "mtime", reverse = true },
  { label = "Modified · oldest first", field = "mtime" },
}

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

local function size_label(bytes)
  for _, unit in ipairs({ "B", "KiB", "MiB", "GiB", "TiB", "PiB" }) do
    if bytes < 1024 or unit == "PiB" then
      return (bytes % 1 == 0 and "%.0f %s" or "%.1f %s"):format(bytes, unit)
    end
    bytes = bytes / 1024
  end
end

-- Sum immediate regular files. Folders and links are never traversed for a status line.
local function totals(entries)
  local dirs, files, links, other, bytes = 0, 0, 0, 0, 0
  for _, e in pairs(entries) do
    if e.kind == "directory" then dirs = dirs + 1
    elseif e.kind == "file" then files, bytes = files + 1, bytes + e.size
    elseif e.kind == "link" then links = links + 1
    else other = other + 1 end
  end
  local function quantity(n, unit) return n .. " " .. unit .. (n == 1 and "" or "s") end
  local parts = { quantity(dirs, "folder"), quantity(files, "file") }
  if links > 0 then parts[#parts + 1] = quantity(links, "link") end
  if other > 0 then parts[#parts + 1] = other .. " other" end
  return table.concat(parts, " · "), dirs + files + links + other, size_label(bytes), files
end

-- One intent per command; the F10 palette and the F1 guide share the grouping.
local sections = { "Navigate", "Create", "Transfer", "Change", "View" }
local section_of = {
  path = "Navigate", open = "Navigate", parent = "Navigate", history = "Navigate", hotlist = "Navigate",
  root = "Navigate", find = "Navigate", switch_pane = "Navigate",
  touch = "Create", mkdir = "Create", symlink = "Create", archive = "Create",
  transfer_copy = "Transfer", move = "Transfer", copy_as = "Transfer", replace = "Transfer", compare = "Transfer",
  mark = "Transfer",
  edit = "Change", rename = "Change", chmod = "Change", remove = "Change", extract = "Change",
  refresh = "View", info = "View", sort = "View", hidden = "View", new_pane = "View",
}

local commands = {
  { "F2", "Path", "path", "Open a path on this pane’s host, ssh://user@alias/path or file:///path", "" },
  { "F3", "Refresh", "refresh", "Read the active directory again", "" },
  { "F4", "Edit", "edit", "Open the selected file in an editor", "" },
  { "F5", "Copy", "transfer_copy", "Copy marked items or the current item to a Files pane you choose", "" },
  { "F6", "Move", "move", "Move marked items or the current item to a Files pane you choose", "" },
  { "F7", "New folder", "mkdir", "Create a directory", "󰉗" },
  { "F8", "Delete", "remove", "Delete marked items or the current item, including directory contents", "" },
  { "F9", "Open as root", "root", "Use the selected folder as this pane’s root (Ctrl+Enter also works)", "", "Root" },
  { "F10", "Actions", "actions", "Choose a command" },
  { "F11", "Compare", "compare", "Mark visible differences by name, kind, size and modification time in this pane and a Files pane you choose", "" },
  { "Ctrl+D", "Hotlist", "hotlist", "Save and revisit local or SSH directories", "" },
  { "Alt+A", "Create archive", "archive", "Pack marked items or the current item into a new .tar.gz", "" },
  { "Alt+C", "Copy As", "copy_as", "Copy one item to an exact destination path under a new name", "" },
  { "Alt+R", "Replace file", "replace", "Copy over existing files or links of the same name in a Files pane you choose", "" },
  { "Alt+X", "Extract archive", "extract", "Unpack one selected archive into a new directory", "" },
  { "Alt+P", "Permissions", "chmod", "Set an octal mode on marked items or the current item", "" },
  { "Alt+L", "Create symlink", "symlink", "Create a symbolic link to the current item on the same host", "" },
  { "Ctrl+E", "Rename", "rename", "Rename the current item", "" },
  { "Alt+N", "New Files pane", "new_pane", "Open a Files pane at this directory", "" },
  { "Ctrl+N", "New file", "touch", "Create an empty file", "" },
  { "Ctrl+G", "Details", "info", "Inspect the selected item", "" },
  { "Ctrl+S", "Sort", "sort", "Choose name, size or modification time and direction", "" },
  { "Ctrl+Y", "History", "history", "Revisit a directory in this pane", "" },
  { "/", "Find", "find", "Find names recursively under this directory", "" },
  { "Alt+H", "Show hidden", "hidden", "Show or hide dotfiles in this pane", "" },
  { "Space", "Mark", "mark", "Toggle a mark and advance (Insert also works)", "" },
  { "Alt+W", "Switch pane", "switch_pane", "Choose a Files pane to focus", "" },
  { "⌫", "Parent", "parent", "Go up from this pane’s root directory", "" },
  { "↵", "Open", "open", "Expand or collapse the folder, or preview the file", "" },
}

function M.new(ui, fs, ops, opts)
  local app, published
  local panes, transfer_ui, hotlist = opts.panes, opts.transfer_ui, {}
  local pane_label = panes and ("#" .. panes.id:sub(-8)) or "Files"
  local panel = { loc = opts.start, entries = {}, children = {}, history = {}, marks = {}, order = sorts[1], hidden = false }

  local function remember(loc)
    for i, item in ipairs(panel.history) do
      if same(item.loc, loc) then table.remove(panel.history, i) break end
    end
    table.insert(panel.history, 1, { label = fs.format(loc), loc = loc })
  end

  -- Keep the raw listings so filtering or folding a folder preserves its marks.
  -- Only refresh directories the user has already expanded.
  local function populate(refresh, reset)
    local retained, children, warning = {}, {}
    local function nodes(entries)
      local visible = {}
      for _, entry in ipairs(entries) do
        entry.id = entry.path
        if panel.marks[entry.path] then retained[entry.path] = entry end
        if entry.is_dir then
          local cached = panel.children[entry.path]
          if cached and refresh then
            local err
            cached, err = fs.list(at(panel.loc, entry.path))
            if not cached then warning = warning or err end
          end
          if not cached then panel.list:collapse(entry) end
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
    panel.children, panel.marks, panel.list.marked = children, retained, {}
    for path in pairs(retained) do panel.list.marked[path] = true end
    panel.list:set_roots(roots, reset)
    return warning
  end

  local function show_listing(loc, entries)
    local changed = not same(panel.loc, loc)
    if changed then
      panel.marks, panel.children = {}, {}
      panel.list:filter("")
    end
    panel.loc, panel.entries, panel.list.empty = loc, entries, "Empty directory"
    panel.counts, panel.count, panel.size = totals(entries)
    -- A new location is not a change; only a refresh of the same one glows.
    panel.list.quiet = changed or nil
    local warning = populate(not changed, changed)
    panel.list.quiet = nil
    if changed then panel.list:select(1) end
    remember(loc)
    if panes and (not published or not same(published, loc)) then
      local ok, err = panes.publish(loc)
      if not ok then
        published = nil
        return err or "Could not publish this Files pane’s directory"
      end
      published = loc
    end
    return warning
  end

  -- A listing that failed on another machine reads as a state with its next
  -- step, not as ssh's own words.
  local function failure_state(loc, err)
    local text = tostring(err or "Cannot read directory")
    local lower = text:lower()
    local host = loc.host
    if host and (lower:find("sign in", 1, true) or lower:find("permission denied", 1, true)
        or lower:find("publickey", 1, true) or lower:find("authentication", 1, true)) then
      return { title = "Sign-in to " .. host .. " failed", key = "F3", hint = "Retry",
        actions = { { nil, "Sign in with ssh in the pane first" } } }
    end
    if host and (lower:find("did not answer", 1, true) or lower:find("timed out", 1, true)
        or lower:find("unreachable", 1, true) or lower:find("refused", 1, true)) then
      return { title = host .. " did not answer", key = "F3", hint = "Retry" }
    end
    return { title = text, key = "F3", hint = "Retry" }
  end

  local function load(loc, select_path)
    local items, err, resolved = fs.list(loc)
    if not items then
      if same(panel.loc, loc) then
        panel.entries, panel.list.empty = {}, failure_state(loc, err)
        panel.counts, panel.count = nil, 0
        populate(false, true)
      end
      return nil, err or "Cannot read directory"
    end
    local warning = show_listing(resolved or loc, items)
    if select_path then panel.list:select_id(select_path) end
    return true, warning
  end

  local function visit(loc, select_path)
    local ok, err = load(loc, select_path)
    app:notify(err, "warning")
    return ok, err
  end

  -- Say where the file went: the preview or editor opens in another pane.
  local function open_pane(action, loc, entry)
    local ok, err = opts.open(action, loc, entry)
    if err then
      app:notify(err, "error")
    else
      local name = ui.display(entry and entry.name or loc.path:match("[^/]+$") or loc.path)
      app:notify((action == "edit" and "Editing " or "Previewing ") .. name .. " →", "success")
    end
    return ok, err
  end

  local function open_entry(entry)
    if entry.is_dir then
      local ok, err = visit(at(panel.loc, entry.path))
      if ok then app:end_source() end
      return ok, err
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
    local size = not entry.is_dir and entry.size and size_label(entry.size)
    local detail = badge and (badge[1] .. (size and "  " .. size or "")) or size
    -- Wide panes without a preview add the modified time in aligned columns
    -- and pull them in next to the names (detail_end).
    local wide = panel.wide_list and not recursive
    if wide and panel.with_time then
      local when = entry.mtime and os.date("%Y-%m-%d %H:%M", entry.mtime) or ""
      detail = ("%s%9s  %s"):format(badge and (badge[1] .. " ") or "  ", size or "", when)
    end
    return {
      label = name .. (entry.is_dir and "/" or "") .. (entry.kind == "link" and " ↗" or ""),
      icon = opts.icons ~= false and style.icon or nil, icon_style = style.color,
      detail = detail, detail_style = badge and badge[2], detail_end = wide and panel.detail_end or nil,
      style = entry.is_dir and "accent" or nil,
    }
  end

  panel.list = ui.tree{
    search_branches = true,
    multiple = true, compact_marks = true, id_of = function(e) return e.path end, search_text = function(e) return e.name end,
    format = function(e) return item_label(e) end,
    on_expand = function(_, e)
      if not panel.children[e.path] then
        local entries, err = fs.list(at(panel.loc, e.path))
        if not entries then app:notify(err or "Cannot read directory", "warning") return false end
        panel.children[e.path] = entries
        populate()
      end
    end,
    on_open = function(_, e) open_entry(e) end,
    on_toggle = function(_, e, marked) panel.marks[e.path] = marked and e or nil end,
  }
  -- New or modified entries glow once after a refresh (ui.motion.glow).
  panel.list.highlight_changes = function(e)
    return (e.kind or "") .. ":" .. tostring(e.size) .. ":" .. tostring(e.mtime) .. ":" .. (e.mode or "")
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
    title = "Find recursively",
    copy = function(e) return fs.format(at(panel.loc, e.path)) end,
    open = function(e) return open_entry(e) end,
    run = function(page, query, cursor, done)
      if fs.search_async then return fs.search_async(page, panel.loc, query, panel.hidden, done) end
      local rows, err = fs.search(panel.loc, query, panel.hidden)
      return done(rows, err)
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
    local host = panel.loc.host or "Local"
    local branch = panel.branch and panel.branch()
    local w = panel.header_width or 80
    local chrome = opts.icons == false and 2 or 4
    local room = w - ui.width(host) - chrome - 4
    local branch_cells = branch and branch ~= "" and ui.width(branch) + chrome + 1 or 0
    if room - branch_cells < 12 then branch, branch_cells = nil, 0 end
    return {
      { text = host, icon = ui.glyph(panel.loc.host and "host" or "local", opts.icons == false and "unicode" or nil) },
      { text = fit_path(panel.loc.path, math.max(4, room - branch_cells)) },
      { text = branch, icon = ui.glyph("branch", opts.icons == false and "unicode" or nil) },
    }
  end }

  local function picker(title, items, picked, index)
    local list = ui.list{
      items = items, index = index, open_on_click = true,
      search_text = function(item) return item.label .. " " .. (item.detail or "") end,
      on_open = function(_, item) app:pop() picked(item) end,
    }
    app:push(ui.app{
      body = ui.column{ ui.status{ left = {{title, "title"}} }, ui.rule(), list },
      focus = list, search = list,
      hints = { { "↵", "Choose", "success", action = "open" }, { "Esc", "Back", "muted", action = "quit" } },
    })
  end

  local function show_hotlist()
    local page, read_error
    if opts.places then
      local saved, err = opts.places.read()
      if saved then
        hotlist = {}
        for i, item in ipairs(saved) do hotlist[i] = item end
      else
        read_error = err or "Could not read the directory hotlist"
      end
    end
    local list = ui.list{
      items = hotlist, empty = "Press F2 to save this directory", open_on_click = true,
      on_open = function(_, item)
        local ok, err = visit(item.loc)
        if ok then app:pop() else page:notify(err, "warning") end
      end,
    }
    page = ui.app{
      body = ui.column{ ui.status{ left = {{"Directory hotlist", "title"}} }, ui.rule(), list },
      focus = list, search = list, keys = { F2 = "add", F8 = "forget" }, edit_notice = read_error,
      hints = {
        { "F2", "Add current", "accent", action = "add" }, { "F8", "Remove bookmark", "warning", action = "forget" },
        { "↵", "Visit", "success", action = "open" }, { "Esc", "Back", "muted", action = "quit" },
      },
      on_key = function(self, key)
        if key ~= "add" and key ~= "forget" then return false end
        local adding, selected = key == "add", list:current()
        local loc = adding and panel.loc or selected and selected.loc
        if not loc then return true end
        if opts.places then
          local ok, err = opts.places.set(loc, adding)
          if not ok then
            self:notify(err or "Could not update the directory hotlist", "warning")
            return true
          end
        end
        if adding then
          list:filter("")
          for _, item in ipairs(hotlist) do
            if same(item.loc, loc) then
              list:select_id(item)
              self:notify("Already in the hotlist", "warning")
              return true
            end
          end
          local item = { label = fs.format(loc), loc = loc }
          hotlist[#hotlist + 1] = item
          list:set_items(hotlist)
          list:select_id(item)
        else
          for i, item in ipairs(hotlist) do
            if item == selected then table.remove(hotlist, i) break end
          end
          list:set_items(hotlist)
        end
        return true
      end,
    }
    app:push(page)
  end

  -- Keep a prompt open on validation or navigation failure. The following
  -- callback runs after dismissal so it can push a confirmation or result page.
  local function prompt(title, initial, placeholder, validate, accepted, help, caption, submit_label)
    local page, field
    local function submit()
      local value, err = validate(field.value)
      if not value then page:notify(err, "warning") return end
      app:pop()
      if accepted then accepted(value) end
    end
    field = ui.field{ value = initial, placeholder = placeholder, on_submit = submit }
    field:handle("select_all")
    page = ui.app{
      body = ui.column{
        ui.status{ left = {{title, "title"}} }, ui.rule(),
        ui.label{ text = caption, style = "heading", hidden = not caption }, field,
        ui.row{ height = 1, ui.button{ label = submit_label or "&OK", on_press = submit },
          ui.button{ label = "&Cancel", on_press = function() app:pop() end } },
        help and ui.text_view{ text = help, style = "muted", focusable = false },
      },
      focus = field, bracketed_paste = true,
      hints = { { "↵", "Accept", "success", action = "open" }, { "Esc", "Cancel", "muted", action = "quit" } },
    }
    app:push(page)
  end

  local function open_files(loc, focus)
    if not panes then app:notify("Files pane registry unavailable", "warning") return end
    local id, err = panes.open(loc, focus)
    if not id then app:notify(err or "Could not open the Files pane", "warning") end
    return id
  end

  -- A picker or confirmation may stay open while another pane navigates.
  local function current_target(source, destination)
    if not same(panel.loc, source.loc) then
      app:notify("Source directory changed. Choose the Files pane again.", "warning")
      return
    end
    local target, err = panes.get(destination.id)
    if not target then
      app:notify(err or "The selected Files pane is unavailable", "warning")
    elseif target.id ~= destination.id or not same(target.loc, destination.loc) then
      app:notify("The selected Files pane changed directory. Choose a pane again.", "warning")
    else
      return target
    end
  end

  local function snapshot_target(target)
    local copy = {}
    for key, value in pairs(target) do copy[key] = value end
    copy.loc = at(target.loc, target.loc.path)
    return copy
  end

  -- The native split can return before its viewer has read the directory over SSH.
  local function await_directory(id, loc, ready)
    local destination = { id = id, loc = loc }
    if panes.get(id) then ready(destination) return end
    local deadline = os.time() + 60
    app:push(ui.app{
      body = ui.column{
        ui.status{ left = {{"Opening Files pane", "title"}} },
        ui.label{ text = fs.format(loc) },
        ui.row{ height = 1, ui.button{ label = "&Cancel", on_press = function() app:pop() end } },
      },
      hints = { { "Esc", "Cancel", "muted", action = "quit" } },
      on_tick = function(_, now)
        local target, err = panes.get(id)
        if target then
          app:pop()
          ready(destination)
          return true
        elseif now >= deadline then
          app:pop()
          app:notify(err or "The new Files pane did not publish its directory", "warning")
          return true
        end
        return false
      end,
    })
  end

  local function choose_pane(title, picked, focus_new)
    if not panes then app:notify("Files pane registry unavailable", "warning") return end
    local targets, err = panes.list()
    if not targets then app:notify(err or "Could not list Files panes", "warning") return end
    local own = panes.get(panes.id)
    local source = { id = panes.id, label = own and own.label or panes.label or "Files",
      loc = at(panel.loc, panel.loc.path) }
    -- Preserve the exact ID and location the user saw, including when the
    -- registry updates its own target records in place while a dialog is open.
    local choices = {}
    for i, target in ipairs(targets) do choices[i] = snapshot_target(target) end
    local function select_target(destination)
      local target = current_target(source, destination)
      if target then picked({ source = source, destination = snapshot_target(target) }) end
    end
    local here = own and { window_id = own.window_id, session_id = own.session_id } or nil
    transfer_ui.pick(app, title, choices, select_target, function()
      prompt(title, "", "Directory or ssh://host/path", function(value)
        local loc, parse_error = fs.parse(value, source.loc)
        if not loc then return nil, parse_error end
        local entries, read_error, resolved = fs.list(loc)
        if not entries then return nil, read_error or "Cannot read directory" end
        return resolved or loc
      end, function(loc)
        local id = open_files(loc, focus_new == true)
        if id and not focus_new then await_directory(id, loc, select_target) end
      end, { "From  " .. fs.format(source.loc) }, "Directory for the new Files pane", "&Open pane")
    end, here)
  end

  local function refresh_after_write(jobs, method)
    local errors = {}
    local _, err = load(panel.loc)
    if err then errors[#errors + 1] = fs.format(panel.loc) .. " · " .. err end
    if not panes then return errors end
    local targets, list_error = panes.list()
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

  local function compare(other_id, other, notify)
    -- Read both snapshots before touching the local listing or its marks.
    local items, err, resolved = fs.list(panel.loc)
    if not items then
      app:notify(fs.format(panel.loc) .. " · " .. (err or "Cannot compare directory"), "warning")
      return true
    end
    local theirs, failure = fs.list(other)
    if not theirs then
      app:notify(fs.format(other) .. " · " .. (failure or "Cannot compare directory"), "warning")
      return true
    end
    -- A directory read can wait on SSH long enough for the chosen pane to move.
    local current = panes.get(other_id)
    if not current or current.id ~= other_id or not same(current.loc, other) then
      if notify then app:notify("The selected Files pane changed. Choose a pane again.", "warning") end
      return notify
    end
    local neighbors = {}
    for _, entry in ipairs(theirs) do neighbors[entry.name] = entry end
    local warning = show_listing(resolved or panel.loc, items)
    local count = 0
    panel.marks, panel.list.marked = {}, {}
    for _, row in ipairs(panel.list.rows) do
      local e = row.item
      local match = neighbors[e.name]
      if not e.parent_id and (not match or e.kind ~= match.kind or e.size ~= match.size or e.mtime ~= match.mtime) then
        panel.marks[e.path], panel.list.marked[e.path] = e, true
        count = count + 1
      end
    end
    if notify then
      local ok, err = panes.notify(other_id, "compare", panel.loc, other)
      if not ok then warning = err or "Could not notify the selected Files pane" end
    end
    app:notify(warning or ("Differences marked · %d"):format(count), "info")
    return true
  end

  local function poll_panes()
    local event = panes and panes.poll()
    if not event then return false end
    if event.kind == "refresh" then
      visit(panel.loc)
    elseif event.kind == "compare" and same(panel.loc, event.to) then
      -- Either pane may have navigated while this request waited in the queue.
      local sender = panes.get(event.source_id)
      if not sender or sender.id ~= event.source_id or not same(sender.loc, event.from) then return false end
      return compare(event.source_id, event.from, false)
    else return false end
    return true
  end

  local function report(summary, errors)
    if #errors == 0 then
      app:notify(summary, "success")
    else
      app:push(ui.app{
        body = ui.column{ ui.status{ left = {{summary, "warning"}} }, ui.rule(), ui.text_view{ text = errors } },
        hints = { { "Esc", "Back", "muted", action = "quit" } },
      })
    end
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

  -- Snapshot the exact source and destination of every item in the question.
  -- Only successful items lose their marks, so a retry targets the remainder.
  local function confirm_jobs(title, method, jobs, select_after, transfer)
    if transfer and not current_target(transfer.source, transfer.destination) then return end
    local function execute()
      if transfer and not current_target(transfer.source, transfer.destination) then return end
      local errors, completed, first_failed = {}, 0, nil
      for _, job in ipairs(jobs) do
        local ok, err = ops[method](job.from, job.mode or job.to)
        if ok then
          completed = completed + 1
          if method ~= "symlink" then
            clear_marks(job.from.path, job.directory and method ~= "chmod")
          end
        else
          first_failed = first_failed or job.from.path
          if method == "copy" and err and err:find("already exists", 1, true) then
            err = err .. ". Use Copy As or Replace file in F10 Actions."
          end
          errors[#errors + 1] = ui.display(fs.format(job.from)) .. " · " .. ui.display(err or "Operation failed")
        end
      end
      local summary = ("%s · %d of %d completed"):format(title, completed, #jobs)
      local refresh_errors = refresh_after_write(jobs, method)
      if first_failed or select_after then panel.list:select_id(first_failed or select_after) end
      for _, err in ipairs(refresh_errors) do errors[#errors + 1] = "Refresh · " .. ui.display(err) end
      report(summary, errors)
    end
    if transfer and (method == "copy" or method == "move" or method == "replace") then
      transfer_ui.confirm(app, { title = title, source = transfer.source, destination = transfer.destination,
        jobs = jobs, icons = opts.icons }, execute)
      return
    end
    local count = #jobs .. (#jobs == 1 and " item" or " items")
    local question = { title .. " " .. count .. "?" }
    if method == "chmod" then question[1] = "Set mode " .. jobs[1].mode .. " on " .. count .. "?" end
    if method == "symlink" then question[1] = "Create this symbolic link?" end
    local verbs = { chmod = "Apply", symlink = "Create" }
    local confirm_opts = { verb = verbs[method] or title, danger = method == "remove" or method == "replace" }
    if method == "remove" then
      -- Name what goes: one item by name, up to five paths with ~ for home, folders only when selected.
      local home = os.getenv and os.getenv("HOME")
      local function shown(loc)
        local text = ui.display(fs.format(loc))
        if home and home ~= "" and text:sub(1, #home + 1) == home .. "/" then text = "~" .. text:sub(#home + 1) end
        return text
      end
      local folders = 0
      for _, job in ipairs(jobs) do if job.directory then folders = folders + 1 end end
      local name = jobs[1].from.path:match("([^/]+)/*$") or jobs[1].from.path
      question = { #jobs == 1 and "Delete " .. ui.display(name) .. "?" or "Delete " .. count .. "?" }
      if folders > 0 then
        question[#question + 1] = (folders == 1 and #jobs == 1 and "This folder and everything in it"
          or "Folders and everything in them") .. " will be deleted permanently."
      else
        question[#question + 1] = #jobs == 1 and "The file will be deleted permanently." or "The files will be deleted permanently."
      end
      question[#question + 1] = ""
      for i, job in ipairs(jobs) do
        if i > 5 then question[#question + 1] = "+" .. (#jobs - 5) .. " more" break end
        question[#question + 1] = (job.directory and "▸ " or "  ") .. shown(job.from)
      end
      app:confirm(question, execute, confirm_opts)
      return
    end
    for _, job in ipairs(jobs) do
      local line = ui.display(fs.format(job.from))
      if method == "symlink" then
        question[#question + 1] = "New link  " .. ui.display(fs.format(job.to))
        line = "Target    " .. line
      elseif job.to then
        line = line .. "  →  " .. ui.display(fs.format(job.to))
      end
      question[#question + 1] = job.directory and "Directory · " .. line or line
    end
    app:confirm(question, execute, confirm_opts)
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

  local function batch(method, title, transfer)
    local entries = recursive_selection()
    if not entries then return end
    local jobs, names = {}, {}
    for _, e in ipairs(entries) do
      if transfer then
        if same(parent(at(panel.loc, e.path)), transfer.destination.loc) then
          app:notify("Source and destination are the same directory. Choose another pane or use Copy As.", "warning")
          return
        elseif names[e.name] then
          app:notify("Two marked items have the same destination name: " .. ui.display(e.name), "warning")
          return
        end
        names[e.name] = true
      end
      if method == "replace" and e.kind ~= "file" and e.kind ~= "link" then
        app:notify("Choose regular files or symbolic links to replace", "warning")
        return
      end
      jobs[#jobs + 1] = { from = at(panel.loc, e.path), directory = e.kind == "directory",
        to = transfer and child(transfer.destination.loc, e.name) or nil }
    end
    confirm_jobs(title, method, jobs, nil, transfer)
  end

  local function permissions()
    local entries = marked_or_current()
    if not entries then return end
    local details = { "Enter a three- or four-digit Unix mode, for example 0640.", "" }
    for _, e in ipairs(entries) do
      details[#details + 1] = e.mode .. "  " .. ui.display(fs.format(at(panel.loc, e.path)))
    end
    prompt("Permissions", "", "Octal mode", function(text)
      if not text:match("^[0-7][0-7][0-7][0-7]?$") then return nil, "Enter three or four octal digits (0–7)" end
      return text
    end, function(mode)
      local jobs = {}
      for i, e in ipairs(entries) do
        jobs[i] = { from = at(panel.loc, e.path), directory = e.kind == "directory", mode = mode }
      end
      confirm_jobs("Permissions", "chmod", jobs)
    end, details)
  end

  local function create_symlink()
    local entry = panel.list:current()
    if not entry then app:notify("Select a target for the link", "warning") return end
    local target = at(panel.loc, entry.path)
    local base, name = parent(target), entry.name .. ".link"
    prompt("Create symlink", fs.format(child(base, name)), "New link path", function(text)
      local link, err = fs.parse(text, base)
      if not link then return nil, err end
      if link.host ~= target.host then return nil, "Choose a link path on the target’s host" end
      if link.path == "/" or same(link, target) then return nil, "Choose a new name for the link" end
      return link
    end, function(link)
      confirm_jobs("Create symlink", "symlink", { { from = target, to = link } })
    end, "The new link will point to " .. ui.display(fs.format(target)))
  end

  local function copy_as(transfer)
    local entries = marked_or_current()
    if not entries then return end
    -- After a partial batch, a single failed mark can be outside the filter.
    -- With multiple marks, the cursor picks which individual copy to rename.
    local e = #entries == 1 and entries[1] or panel.list:current()
    if not e then app:notify("Select the item to copy under a new name", "warning") return end
    local src, base = at(panel.loc, e.path), transfer.destination.loc
    prompt("Copy As", fs.format(child(base, e.name)), "New destination path", function(text)
      local dest, err = fs.parse(text, base)
      if not dest then return nil, err end
      if dest.path == "/" or same(dest, src) then return nil, "Choose a new destination name" end
      return dest
    end, function(dest)
      confirm_jobs("Copy", "copy", { { from = src, to = dest, directory = e.kind == "directory" } }, nil, transfer)
    end, "Enter the full destination path or a name relative to the selected pane. Existing destinations are preserved.")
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
    local function validate(text)
      local dest, err = fs.parse(text, base)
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
      if not current_target(transfer.source, transfer.destination) then return end
      local question = { "Create " .. ui.display(fs.format(dest)) .. "?", "", "Include:" }
      for _, src in ipairs(sources) do question[#question + 1] = ui.display(fs.format(src)) end
      app:confirm(question, function()
        if not current_target(transfer.source, transfer.destination) then return end
        local ok, err = ops.archive(sources, dest)
        if ok then
          for _, e in ipairs(entries) do clear_marks(e.path, e.kind == "directory") end
        end
        local errors = refresh_after_write({ { to = dest } }, "archive")
        if not ok then table.insert(errors, 1, ui.display(err or "Could not create archive")) end
        report(ok and "Created " .. fs.format(dest) or "Create archive failed", errors)
      end)
    end, extracting and "Enter a new directory for the extracted files." or "Enter a new .tar.gz or .tgz archive path.")
  end

  local function name_prompt(method, title, entry)
    local function validate(name)
      if name == "" or name == "." or name == ".." or name:find("/", 1, true) then
        return nil, "Enter one file or directory name"
      end
      if entry and name == entry.name then return nil, "Enter a different name" end
      local current = entry or panel.list:current()
      return child(current and parent(at(panel.loc, current.path)) or panel.loc, name)
    end
    prompt(title, entry and entry.name or "", "Name", validate, function(dest)
      local job = entry and { from = at(panel.loc, entry.path), to = dest } or { from = dest }
      confirm_jobs(title, method, { job }, dest.path)
    end)
  end

  local keys = { [" "] = "mark", ["[2~"] = "mark", ["[57348u"] = "mark" }
    -- Rex labels the pane with its short block ID; the guide repeats it.
  local hints, shortcuts, menu_items = { ui.views_hint }, { title = "Files · " .. pane_label }, {}
  -- The footer drops hints by priority as the pane narrows. Actions lists every command.
  local priorities = { actions = 1, hidden = 2, transfer_copy = 1, move = 1 }
  local hidden_hint, alt_keys = nil, {}
  for _, c in ipairs(commands) do
    local key, label, action = c[1], c[2], c[3]
    local fkey = key:match("^F%d+$")
    if fkey then keys[key] = action end
    local alt = key:match("^Alt%+(%u)$")
    if alt then alt_keys[alt:lower()] = action end
    local ctrl = key:match("^Ctrl%+(%u)$")
    if ctrl then
      keys[string.char(ctrl:byte() - 64)] = action
      keys["[" .. ctrl:lower():byte() .. ";5u"] = action
    end
    if action ~= "actions" then
      menu_items[#menu_items + 1] = {
        label = label, detail = key, action = action, icon = opts.icons ~= false and c[5] or nil,
      }
    end
    if action == "actions" then shortcuts[#shortcuts + 1] = { key, c[4] } end
    if fkey or action == "hidden" then
      local hint = { key, label, action == "remove" and "danger" or "accent", action = action,
        priority = priorities[action], short = c[6] }
      if action == "hidden" then hidden_hint = hint end
      hints[#hints + 1] = hint
    end
  end
  for _, name in ipairs(sections) do
    shortcuts[#shortcuts + 1] = { section = name }
    for _, c in ipairs(commands) do
      if section_of[c[3]] == name then shortcuts[#shortcuts + 1] = { c[1], c[4] } end
    end
  end
  shortcuts[#shortcuts + 1] = { section = "Keys" }
  shortcuts[#shortcuts + 1] = { "↑ ↓ / PgUp PgDn", "Move the selection" }
  shortcuts[#shortcuts + 1] = { "Tab / Shift+Tab", "Switch views" }
  shortcuts[#shortcuts + 1] = { "← / →", "Collapse or select the parent / expand or select the first child" }
  shortcuts[#shortcuts + 1] = { "Marks", "Marked items stay in the batch when hidden or filtered" }
  shortcuts[#shortcuts + 1] = { "Esc", "Dismiss or close Commander" }

  local function handle(self, key, y)
    if key == "accelerator" then key = alt_keys[y] or key end
    local entry = panel.list:current()
    if key == "switch_pane" then
      choose_pane("Focus Files pane", function(transfer)
        local ok, err = panes.focus(transfer.destination.id)
        if not ok then self:notify(err or "Could not focus the selected Files pane", "warning") end
      end, true)
    elseif key == "new_pane" then open_files(panel.loc, true)
    elseif key == "parent" or key == "backspace" then
      if panel.loc.path ~= "/" then visit(parent(panel.loc), panel.loc.path) end
    elseif key == "root" then
      if entry and entry.is_dir then open_entry(entry) else self:notify("Select a folder to use as root", "warning") end
    elseif key == "mark" then
      if panel.list:toggle() then panel.list:handle("down") end
    elseif key == "transfer_copy" or key == "replace" or key == "move" then
      local method = key == "transfer_copy" and "copy" or key
      local title = method:gsub("^%l", string.upper)
      choose_pane(title .. " to Files pane", function(transfer) batch(method, title, transfer) end)
    elseif key == "copy_as" then choose_pane("Copy As to Files pane", copy_as)
    elseif key == "remove" then batch("remove", "Delete")
    elseif key == "chmod" then permissions()
    elseif key == "symlink" then create_symlink()
    elseif key == "compare" then
      choose_pane("Compare with Files pane", function(transfer)
        compare(transfer.destination.id, transfer.destination.loc, true)
      end)
    elseif key == "hotlist" then show_hotlist()
    elseif key == "archive" or key == "extract" then
      choose_pane(key == "extract" and "Extract to Files pane" or "Create archive in Files pane",
        function(transfer) archive_prompt(transfer, key == "extract") end)
    elseif key == "mkdir" then name_prompt("mkdir", "Create directory")
    elseif key == "touch" then name_prompt("touch", "Create file")
    elseif key == "rename" then
      if entry then name_prompt("move", "Rename", entry) else self:notify("Select an item to rename", "warning") end
    elseif key == "path" then
      prompt("Open directory", fs.format(panel.loc), "Path or SSH address", function(value)
        local loc, err = fs.parse(value, panel.loc)
        if not loc then return nil, err end
        return visit(loc)
      end, nil, {
        "/path opens on this pane’s host. Use file:///path for the Rex server.",
        "ssh://user@alias/path opens a remote directory. Add a port after the host, as in ssh://alias:2222/path.",
        "Use brackets for IPv6, as in ssh://user@[::1]:2222/path.",
        "ssh://alias opens the remote home. ssh://alias/ opens the remote root.",
      })
    elseif key == "history" then
      picker("Directory history", panel.history, function(item) visit(item.loc) end)
    elseif key == "sort" then
      local index
      for i, order in ipairs(sorts) do if panel.order == order then index = i end end
      picker("Sort directories and files", sorts, function(order) panel.order = order populate() end, index)
    elseif key == "hidden" then
      panel.hidden = not panel.hidden
      populate()
    elseif key == "edit" or key == "info" then
      if not entry then self:notify("Select an item first", "warning")
      elseif key == "edit" and entry.is_dir then self:notify("Select a file to edit", "warning")
      else open_pane(key, at(panel.loc, entry.path), entry) end
    elseif key == "actions" then
      self:palette{ title = "Files" }
    elseif key == "find" then self:handle("text", "/")
    else return false end
    return true
  end

  local summary, selection = ui.status{}, ui.status{}
  -- From 120 columns the listing shares the pane with a preview of the
  -- selected entry; narrower or short panes keep the plain listing.
  local listing, split = panel.list, nil
  if opts.preview then
    split = ui.split{ master = panel.list, detail = opts.preview.view, collapse = "hidden", min_side_height = 10,
      on_select = function(_, e)
        if not e then return opts.preview:show(nil) end
        opts.preview:show(e, at(panel.loc, e.path), app, panel.badge and panel.badge(e))
      end }
    listing = split
  end
  app = ui.app{
    body = ui.column{ panel.header, listing, summary, selection },
    keys = keys, focus = panel.list, search = panel.list, copy_label = "Copy path",
    hints = hints, shortcuts = shortcuts, icons = opts.icons,
    -- F10 lists every command in the shared palette, each with its key.
    actions = function()
      local out = {}
      for _, name in ipairs(sections) do
        for _, m in ipairs(menu_items) do
          if section_of[m.action] == name then
            out[#out + 1] = { label = m.label, key = m.detail, action = m.action, icon = m.icon, section = name }
          end
        end
      end
      return out
    end,
    before_frame = function(_, w)
      hidden_hint.checked = panel.hidden
      panel.header_width = w
      -- A wide list keeps its details near the names; without the preview it
      -- also shows the modified time.
      panel.wide_list = w >= 80
      panel.with_time = not (split and split.mode == "side")
      if panel.wide_list then
        -- Measure the names only when the rows change, not on every frame:
        -- a busy directory can hold thousands of entries.
        local rows = panel.list.rows or {}
        if rows ~= panel.measured_rows or #rows ~= panel.measured_count then
          local longest = 0
          for _, row in ipairs(rows) do
            local e = row.item
            local cells = ui.width(e.guide or "") + ui.width(e.name or "") + (e.is_dir and 1 or 0) + (e.kind == "link" and 2 or 0)
            if cells > longest then longest = cells end
          end
          panel.measured_rows, panel.measured_count, panel.longest_name = rows, #rows, longest
        end
        panel.detail_end = panel.longest_name + 4 + (opts.icons ~= false and 2 or 0) + 4 + (panel.with_time and 29 or 12)
      end
    end,
    on_key = handle,
    on_tick = poll_panes,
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
      if not panel.watch_pending or (panel.watch_rest and clock < panel.watch_rest) then return false end
      changed, panel.watch_pending = panel.watch_pending, nil
      local started = os.clock()
      load(panel.loc)
      -- A big folder that keeps changing (/tmp) re-lists at most every 30 s or
      -- more; F3 still reads it at once.
      local entries = #(panel.entries or {})
      local rest = math.max(1, 10 * (os.clock() - started), entries > 2000 and math.max(30, entries / 200) or 0)
      panel.watch_rest = os.clock() + rest
      opts.watch:hold(panel.watch_rest)
      if panel.on_watch then panel.on_watch(changed) end
      return true
    end } or nil,
    on_refresh = function()
      visit(panel.loc)
      if split then split.shown_key, split.shown_once = nil, nil end
    end,
    selection_value = function()
      local e = panel.list:current()
      if e then return fs.format(at(panel.loc, e.path)) end
    end,
    on_layout = function(self, w, h)
      summary.hidden = h < 3 or self.source ~= nil
      selection.hidden = true
      if summary.hidden then return end
      -- Before the first listing arrives (it loads in the background) there are no counts yet.
      local shown = panel.visible_roots or 0
      if panel.list.query ~= "" then
        shown = 0
        for _, row in ipairs(panel.list.rows) do
          if not row.item.parent_id then shown = shown + 1 end
        end
      end
      local directory = panel.counts and (panel.counts .. " · " .. panel.size)
        or (self.loading and "Reading " .. fs.format(panel.loc) .. "…" or "Directory unavailable")
      if shown < (panel.count or 0) then directory = directory .. " · " .. shown .. " shown" end
      local left = { { directory, "muted" } }
      local entry = panel.list:current()
      local right = {}
      if next(panel.marks) then
        local _, count, size, files = totals(panel.marks)
        right = { { "✓ " .. count .. " marked", "warning" }, { files > 0 and " · " .. size .. " in files" or "", "muted" } }
      elseif entry then
        right = { { ui.display(entry.name), "title" },
          { " · " .. (entry.kind == "file" and size_label(entry.size) or entry.kind), "muted" } }
      end
      local stack = #right > 0 and ui.measure(left) + 3 + ui.measure(right) > w
      if stack and h >= 5 then
        selection.hidden, selection.left = false, right
        summary.left, summary.right = left, nil
      elseif stack then
        summary.left, summary.right = right, nil
      else summary.left, summary.right = left, right end
    end,
  }
  -- files_reveal opens at a file's directory with the file selected. List the
  -- first location in the background: the pane draws at once with a skeleton
  -- under its headings, even when the directory is large or remote.
  if fs.list_async then
    local start = panel.loc
    -- Skeleton rows hold the list's place until the first listing lands.
    panel.list.received, panel.list.loading = nil, true
    fs.list_async(app, start, function(items, err, resolved)
      panel.list.loading = nil
      if not same(panel.loc, start) then return false end
      if not items then
        panel.entries, panel.list.empty = {}, failure_state(start, err)
        panel.counts, panel.count = nil, 0
        populate(false, true)
        app:notify(err, "warning")
        return true
      end
      local warning = show_listing(resolved or start, items)
      if opts.select then panel.list:select_id(opts.select) end
      if warning then app:notify(warning, "warning") end
      return true
    end)
  else
    visit(panel.loc, opts.select)
  end
  -- Re-root from outside (the work pane moved to another machine).
  panel.visit = visit
  return app, panel
end

return M
