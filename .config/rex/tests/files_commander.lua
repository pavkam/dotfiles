-- Exercise the actual toolkit frame, bindings, click targets and dialogs with
-- deterministic I/O. Run with lua .config/rex/tests/files_commander.lua.
local function notice_text(app) return app.notice and app.notice.text or app.edit_notice end
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
-- A desktop clipboard tool, so copies go through the fake host's exec.
ui.clipboard_writer = function() return { "pbcopy" } end
local commander = dofile(root .. "/plugins/files/commander.lua")
local transfer_ui = dofile(root .. "/plugins/files/transfer_ui.lua")
local checks = 0
local function eq(a, b, context)
  checks = checks + 1
  assert(a == b, ("%s: expected %s, got %s"):format(context or "check", tostring(b), tostring(a)))
end
local function format(loc) return (loc.host and "ssh://" .. loc.host or "") .. loc.path end
local function entry(path, kind, size)
  return { path = path, name = path:match("[^/]+$"), kind = kind or "file", is_dir = kind == "directory",
    size = size or 0, mtime = size or 0, mode = kind == "directory" and "drwx------" or "-rw-------" }
end

local function snapshot(record)
  local result = {}
  for key, value in pairs(record) do result[key] = value end
  return result
end

local function block_id(n)
  local suffix = n == 2 and "deadbeef" or "cafefeed"
  return ("block:00000000-0000-7000-8000-%04x%s"):format(n, suffix)
end
local work_id, out_id, other_work_id = block_id(1), block_id(2), block_id(3)
local server_id, mirror_id = block_id(4), block_id(5)

local function fixture(opts)
  opts = opts or {}
  local ctx = { opened = {}, writes = {}, reads = {}, search = {}, chmod_failures = {} }
  local src = "/src"
  local dirs = {
    ["/src"] = { entry("/src/b", "file", 7), entry("/src/a", "file", 3),
      entry("/src/sub", "directory"), entry("/src/.hidden") },
    ["/src/sub"] = { entry("/src/sub/deep") },
    ["/out"] = {},
    ["/"] = { entry("/src", "directory") },
    ["ssh://user@box/src"] = { entry("/src/b", "file", 99) },
  }
  ctx.dirs = dirs
  local fs = { format = format }
  ctx.fs = fs
  function fs.parse(value, base)
    local host, path = value:match("^ssh://([^/]+)(/.*)$")
    if host then return { host = host, path = path } end
    local local_path = value:match("^file://(/.*)$")
    if local_path then return { path = local_path } end
    if value == "" then return nil, "Enter a path" end
    return { host = base.host, path = value:sub(1, 1) == "/" and value or base.path .. "/" .. value }
  end
  function fs.list(loc)
    local key = format(loc)
    ctx.reads[#ctx.reads + 1] = key
    local items = dirs[key == "/alias" and src or key]
    if not items then return nil, "Directory unavailable" end
    local listing = {}
    for i, item in ipairs(items) do listing[i] = snapshot(item) end
    return listing, nil, key == "/alias" and { path = src } or nil
  end
  function fs.identify(locs)
    local found = {}
    for i, loc in ipairs(locs) do
      found[i] = { missing = true }
      for _, item in ipairs(dirs[format{ host = loc.host, path = loc.path:match("^(.+)/") or "/" }] or {}) do
        if item.path == loc.path then
          found[i] = snapshot(item)
          found[i].identity = "identity of " .. loc.path
        end
      end
    end
    return found
  end
  function fs.search(loc, query, hidden)
    ctx.search = { format(loc), query, hidden }
    return { dirs["/src/sub"][1] }
  end
  local function lookup(loc)
    local parent = loc.path:match("^(.*)/") or ""
    local items = assert(dirs[format{ host = loc.host, path = parent ~= "" and parent or "/" }])
    for i, item in ipairs(items) do if item.path == loc.path then return items, i end end
    return items
  end
  local ops = {}
  function ops.chmod(loc, mode)
    local path = format(loc)
    ctx.writes[#ctx.writes + 1] = { action = "chmod", from = path, mode = mode }
    if ctx.chmod_failures[path] then return nil, ctx.chmod_failures[path] end
    local items, index = lookup(loc)
    items[index].mode = mode
    return true
  end
  function ops.symlink(target, link)
    assert(target.host == link.host)
    ctx.writes[#ctx.writes + 1] = { action = "symlink", from = format(target), to = format(link) }
    local items, index = lookup(link)
    if index then return nil, "Destination exists" end
    items[#items + 1] = entry(link.path, "link")
    return true
  end
  function ops.archive(sources, dest)
    local paths = {}
    for i, loc in ipairs(sources) do paths[i] = format(loc) end
    ctx.writes[#ctx.writes + 1] = { action = "archive", paths = paths, to = format(dest) }
    local items, existing = lookup(dest)
    if existing then return nil, "Destination exists" end
    items[#items + 1] = entry(dest.path)
    return true
  end
  function ops.members() return "file-one\nfile-two\n" end
  function ops.extract(src_loc, dest)
    ctx.writes[#ctx.writes + 1] = { action = "extract", from = format(src_loc), to = format(dest) }
    local items, existing = lookup(dest)
    if existing then return nil, "Destination exists" end
    items[#items + 1] = entry(dest.path, "directory")
    return true
  end
  for _, name in ipairs({ "copy", "replace", "move", "remove", "mkdir", "touch" }) do
    ops[name] = function(from, to)
      local call = { action = name, from = format(from), to = to and format(to) }
      ctx.writes[#ctx.writes + 1] = call
      local source, index = lookup(from)
      if name == "touch" or name == "mkdir" then
        if index then return nil, "Destination exists" end
        source[#source + 1] = entry(from.path, name == "mkdir" and "directory" or "file")
        return true
      end
      assert(index, "Missing source")
      if to then
        local target, existing = lookup(to)
        if name == "replace" and not existing then return nil, "Destination missing" end
        if existing and name ~= "replace" then return nil, "Destination exists" end
        target[existing or #target + 1] = entry(to.path, source[index].kind, source[index].size)
      end
      if name == "move" or name == "remove" then table.remove(source, index) end
      return true
    end
  end
  ctx.apps, ctx.targets, ctx.inbox, ctx.order = {}, {}, {}, {}
  ctx.focused, ctx.new_panes = work_id, {}
  local function get(id)
    local target = ctx.targets[id]
    if not target or not target.loc then return nil, "Files pane unavailable" end
    local copy = snapshot(target)
    copy.loc = snapshot(target.loc)
    return copy
  end
  local function instance(label, start, window)
    local id = block_id(#ctx.order + 1)
    ctx.order[#ctx.order + 1] = id
    ctx.inbox[id] = {}
    ctx.targets[id] = { id = id, label = label, session_id = "session:test", window_id = window }
    local panes = {
      id = id, get = get,
      list = function()
        local targets = {}
        for _, candidate in ipairs(ctx.order) do
          if candidate ~= id and ctx.targets[candidate] then targets[#targets + 1] = get(candidate) end
        end
        return targets, nil, get(id)
      end,
      relabel = function() end,
      set_marks = function(_, count)
        ctx.targets[id].marks = count
        ctx.mark_updates = (ctx.mark_updates or 0) + 1
        return true
      end,
      publish = function(loc)
        ctx.targets[id].marks = 0
        ctx.targets[id].loc = snapshot(loc)
        return true
      end,
      focus = function(target)
        if not ctx.targets[target] then return nil, "Files pane unavailable" end
        ctx.focused = target
        return true
      end,
      open = function(loc, focus)
        local new_id = instance("Files", snapshot(loc), window)
        ctx.new_panes[#ctx.new_panes + 1] = { id = new_id, loc = snapshot(loc), focus = focus }
        if focus then ctx.focused = new_id end
        return new_id
      end,
      notify = function(target, kind, from, to, marks)
        if not ctx.targets[target] then return nil, "Files pane unavailable" end
        local queue = ctx.inbox[target]
        queue[#queue + 1] = { source_id = id, kind = kind, marks = marks, from = snapshot(from), to = snapshot(to) }
        return true
      end,
      waiting = function() return #ctx.inbox[id] > 0 end,
      events = function()
        local events = {}
        for i, event in ipairs(ctx.inbox[id]) do events[i] = event end
        return events
      end,
      done = function(event) assert(table.remove(ctx.inbox[id], 1) == event, "Events are handled in order") end,
      later = function() end,
    }
    local icons = opts.icons == true
    local app, panel = commander.new(ui, fs, ops, {
      preferences = ui.preferences("files", false), start = start, panes = panes, icons = icons,
      transfer_ui = transfer_ui.new(ui, fs, icons), places = opts.places,
      host = { exec = function(_, request)
        ctx.clipboard = request.stdin
        return { ok = true }
      end },
      open = function(action, loc, item)
        ctx.opened[#ctx.opened + 1] = { action, format(loc), item }
        return true
      end,
    })
    panel.branch = opts.branch
    panel.badge = opts.badge
    panel.following = opts.following
    -- The loop makes a pass after each key, which reads what that key asked for.
    local handle = app.handle
    function app:handle(...)
      local handled = handle(self, ...)
      self:poll_work()
      return handled
    end
    ctx.apps[id] = app
    return id
  end
  function ctx.close(id)
    ctx.apps[id], ctx.targets[id], ctx.inbox[id] = nil, nil, nil
  end
  local starts = {
    { "Workspace", { path = src } }, { "Exports", { path = "/out" } }, { "Workspace", { path = src } },
    { "Files", { host = "user@box", path = src } }, { "Files", { host = "user@box", path = src } },
  }
  for i = 1, opts.count or #starts do
    instance(starts[i][1], starts[i][2], i < 4 and "window:work" or "window:remote")
  end
  return ctx
end

local function frame(app, width, height)
  app:poll_work() -- folders are read between frames
  local rows = app:frame(width or 100, height or 23)
  for i = 1, height or 23 do
    rows[i] = (rows[i] or ""):gsub("\27%[[%d;]*m", "")
    assert(ui.width(rows[i]) <= (width or 100), "Row extends outside the pane: " .. rows[i])
    assert(not rows[i]:find("\27", 1, true), "Unexpected escape sequence")
  end
  local active = app
  while #active.pages > 0 do active = active.pages[#active.pages] end
  if active.footer_offset then
    for i = active.footer_offset + 1, #rows do
      for _, label in ipairs({ "Tab ", "↑↓ Move", "↑↓←→ Move", "Space Mark" }) do
        local line = rows[i]:gsub("Tab complete", "")
        assert(not line:find(label, 1, true), "Unexpected navigation hint " .. rows[i])
      end
    end
  end
  return table.concat(rows, "\n")
end
local function page(app) return app.pages[#app.pages] or app end
local function press(app, raw)
  local action = assert(page(app):binding(raw), "No binding for " .. raw)
  app:handle(action)
end
local function enter(app) frame(app) press(app, "\r") end
local function choose(app, query)
  assert(page(app) ~= app, "Destination picker must open before selecting " .. query)
  frame(app)
  app:handle("insert", query)
  eq(#page(app).focus.rows, 1, "Unique picker match for " .. query)
  enter(app)
end
local function path(app, value)
  press(app, "F2")
  frame(app)
  app:handle("insert", value)
  enter(app)
end
local function accept(app)
  frame(app)
  press(app, "\t")
  enter(app)
end
local function check_paths(app, index, from, to)
  frame(app)
  app:handle("first")
  for _ = 2, index do press(app, "[B") end
  enter(app)
  local detail = frame(app)
  local function address(label)
    -- A host heading has a rule and exactly one blank row before its path.
    local host, path = detail:match(label .. "  (%S+) ─[^\n]*\n *\n *([^\n]+)")
    assert(host and path, detail)
    return (host == "Local" and "" or "ssh://" .. host) .. path:match("^(.-)%s*$")
  end
  eq(address("Source"), from, "Exact source displayed for job " .. index)
  eq(address("Destination"), to, "Exact destination displayed for job " .. index)
  eq(page(app):selected_value(), to, "Path detail copies the full destination")
  app:handle("quit")
end
local function select_item(app, name)
  assert(app.focus, "No list focus")
  for i, row in ipairs(app.focus.rows) do
    if row.item.name == name then app.focus:select(i) return end
  end
  error("Missing visible item " .. name)
end
local function click_action(app, action, width, height)
  frame(app, width, height)
  for _, hit in ipairs(app.footer_hits) do
    if hit.action == action then
      app:handle("click", app.footer_offset + hit.row, hit.first)
      return
    end
  end
  error("No footer button for " .. action)
end

local function deliver(t, id, kind, from, to)
  local queue = t.inbox[id]
  local event = assert(queue[1], "Missing " .. kind .. " for the " .. id)
  eq(event.kind, kind)
  eq(format(event.from), from)
  eq(format(event.to), to)
  local before = #queue
  t.now = (t.now or os.time()) + 1
  t.apps[id].needs_frame = nil
  local redraw = t.apps[id]:on_tick(t.now)
  redraw = redraw or t.apps[id].needs_frame or false
  t.apps[id]:poll_work()
  eq(#queue, before - 1, "Receiver polled its own endpoint")
  return redraw
end

-- Color and identify each category independently, including the visible count.
do
  local t = fixture{ count = 1, icons = true }
  local app = t.apps[work_id]
  local entries = t.dirs["/src"]
  entries[#entries + 1] = entry("/src/link", "link")
  entries[#entries + 1] = entry("/src/pipe", "other")
  app:on_refresh()
  app:poll_work()
  local metrics = { { "folder", "accent", "1", "folder" }, { "file", "info", "3", "files" },
    { "link", "special", "1", "link" }, { "other", "warning", "1", "other" },
    { "storage", "success", "10 B" }, { "visible", "bright", "5", "shown" } }
  for _, width in ipairs{ 50, 140 } do
    local summary
    for _, row in ipairs(app:frame(width, 20)) do
      if row:find(ui.icon("storage"), 1, true) then summary = row end
    end
    assert(summary and ui.width((summary:gsub("\27%[[%d;]*m", ""))) <= width)
    local gap = ui.icon_set() == "nerd" and "  " or " "
    assert(summary:find(ui.glyph("visible") .. gap .. "5", 1, true), "Leave space after the eye")
    for _, metric in ipairs(metrics) do
      local icon, style, value, label = (table.unpack or unpack)(metric)
      assert(summary:find(ui.paint(ui.theme[style], ui.icon(icon) .. value), 1, true), icon)
      if label then eq(summary:find(" " .. label, 1, true) ~= nil, width == 140, icon) end
    end
  end
end

-- The summary shares the tree's icons. Only the name is shortened and
-- neither its icon nor the status text belongs to the copied path.
for _, icons in ipairs{ true, false } do
  local t = fixture{ count = 1, icons = icons, following = "Build" }
  local app = t.apps[work_id]
  local long = string.rep("界", 22) .. ".lua"
  table.insert(t.dirs["/src"], entry("/src/" .. long, "file", 42))
  app:on_refresh()
  local folder = ui.file_style{ file = false }.icon
  local file = ui.file_style{ file = true, name = long }.icon
  local wide = frame(app, 150, 20)
  assert(not wide:find("Following", 1, true) and wide:find("52 B", 1, true), wide)
  for _, width in ipairs{ 30, 50, 150 } do
    select_item(app, "sub")
    local text = frame(app, width, 20)
    local status = assert(text:match("[^\n]*sub · directory[^\n]*"), text)
    eq(status:find(folder .. " sub", 1, true) ~= nil, icons)
    if width == 30 then
      assert(not text:find("Following", 1, true), text)
      assert(text:find("52 B", 1, true), text)
    end
    select_item(app, long)
    text = frame(app, width, 20)
    status = assert(text:match("[^\n]* · 42 B[^\n]*"), text)
    eq(status:find(file .. " 界", 1, true) ~= nil, icons)
    eq(status:find("…", 1, true) ~= nil, width < 60)
    press(app, "\3")
    eq(t.clipboard, "/src/" .. long)
  end
  path(app, "/out")
  assert(not frame(app, 150):find("Following", 1, true), "Manual navigation stops following")
end

-- A hidden branch must leave the path strip empty of any boolean label.
for _, icons in ipairs({ false, true }) do
  local t = fixture{ count = 1, icons = icons, branch = function() return "main" end }
  local app = t.apps[work_id]
  app.compact_max = 50
  for _, width in ipairs({ 50, 51, 50 }) do
    local header = frame(app, width):match("^[^\n]*")
    eq(header:find("false", 1, true), nil, "No boolean in the Files header")
    eq(header:find("main", 1, true) ~= nil, width > 50, "Branch visibility at " .. width)
    assert(header:find("/src", 1, true), header)
  end
end

-- Git state always leads the row, ahead of cursor, marks and nested guides.
for _, icons in ipairs({ false, true }) do
  local badges = { sub = { "●", "warning" }, a = { "M", "warning" }, deep = { "?", "success" } }
  local t = fixture{ count = 1, icons = icons, branch = function() return "main" end,
    badge = function(e) return badges[e.name] end }
  local app = t.apps[work_id]
  for _, width in ipairs({ 24, 50, 100, 180 }) do
    local listing = frame(app, width)
    local folder, changed, clean = listing:match("^[^\n]*\n([^\n]*)\n([^\n]*)\n([^\n]*)")
    assert(folder:match("^● ❯   ▸ .*sub/"), folder)
    assert(changed:match("^M       .*a%s+3 B"), changed)
    eq(changed:find("a", 1, true), clean:find("b", 1, true), "Aligned names at " .. width)
  end
  press(app, "[B")
  press(app, "\3")
  eq(t.clipboard, "/src/a", "Copy excludes Git state")
  frame(app, 50)
  app:handle("click", 2, 7)
  for _, width in ipairs({ 24, 50, 180 }) do
    local expanded = frame(app, width)
    assert(expanded:match("\n● ❯   ▾ .*sub/"), expanded)
    assert(expanded:match("\n%?     └─ .*deep"), expanded)
  end
  app:handle("click", 3, 1)
  eq(app.focus:current().name, "deep")
  eq(#app.focus:selected_items(), 0, "Git cell only selects the row")
  app:handle("click", 3, 5)
  assert(frame(app, 50):match("\n%? ❯ ✓ └─ .*deep"), "Mark cell stays separate from Git")
  eq(#app.focus:selected_items(), 1)
  app:handle("click", 2, 7)
  assert(frame(app, 50):match("\n● ❯   ▸ .*sub/"), "Click still folds the branch")
end

-- Esc clears marks and the Shift anchor without disturbing the viewport.
for _, gesture in ipairs({ "one", "several", "keys", "mouse" }) do
  local t = fixture{ count = 1 }
  local app = t.apps[work_id]
  for i = 1, 24 do table.insert(t.dirs["/src"], entry(("/src/item-%02d"):format(i))) end
  press(app, "\18")
  frame(app, 100, 14)
  app:handle("last")
  frame(app, 100, 14)
  if gesture == "keys" then press(app, "[1;2A")
  elseif gesture == "mouse" then app:handle("shift_click", 3, 14)
  else
    app.focus:toggle()
    if gesture == "several" then app:handle("up") app.focus:toggle() end
  end
  frame(app, 100, 14)
  local list = app.focus
  local index, top = list.index, list.top
  assert(#list:selected_items() >= (gesture == "one" and 1 or 2))
  if gesture == "mouse" then
    local esc
    for _, hit in ipairs(app.footer_hits) do if hit.action == "quit" then esc = hit end end
    assert(esc)
    app:handle("click", app.footer_offset + esc.row, esc.first)
  else app:handle("quit") end
  frame(app, 100, 14)
  assert(not app.closed and not list.mark_range and not next(list.marked))
  eq(t.targets[work_id].marks, 0)
  eq(#list:selected_items(), 0)
  eq(list.index, index)
  eq(list.top, top)
  app:handle("quit")
  assert(app.closed, "Esc with only a cursor closes Files")
end
do
  local t = fixture{ count = 1 }
  local app = t.apps[work_id]
  frame(app)
  app.focus:toggle()
  app:handle("text", "sub")
  app:handle("quit")
  assert(not app.closed and #app.focus:selected_items() == 1 and app:search_box().value == "")
  press(app, "F1")
  app:handle("quit")
  assert(not app.closed and #app.focus:selected_items() == 1 and #app.pages == 0)
end

-- Visible ranges share an anchor across a nested tree, the keyboard and
-- the mouse. Clicking a mark cell with Shift never toggles it individually.
do
  local t = fixture()
  local app = t.apps[work_id]
  local function marked(count, names)
    local items, paths = app.focus:selected_items(), {}
    eq(#items, count)
    eq(t.targets[work_id].marks, count, "Published mark count")
    for _, e in ipairs(items) do paths[#paths + 1] = e.name end
    table.sort(paths)
    eq(table.concat(paths, " "), names)
    assert(frame(app, 52):find(count .. " marked", 1, true))
  end
  frame(app, 52)
  press(app, "[C")
  press(app, "[B") -- sub/deep is the anchor
  frame(app, 52)
  local updates = t.mark_updates or 0
  press(app, "[1;2F")
  marked(3, "a b deep")
  eq(t.mark_updates, updates + 1, "One publication per range, including Shift+End")
  app:handle("shift_click", 4, 3)
  marked(2, "a deep")
  press(app, "[1;2A")
  marked(1, "deep")
  app:handle("shift_click", 2, 5)
  marked(2, "deep sub")
  eq(#app.focus.rows, 4, "Shift+click on the disclosure keeps the folder expanded")
  press(app, "[1;2C")
  marked(1, "deep")
  press(app, "[1;2D")
  marked(2, "deep sub")
  press(app, "[1;2B")
  marked(1, "deep")
  press(app, "[1;2B")
  marked(2, "a deep")
  eq(#t.opened, 0)
  press(app, "F5")
  choose(app, out_id)
  local review = frame(app)
  assert(review:find("2 items", 1, true), review)
  app:handle("accelerator", "o")
  eq(#t.writes, 2)
  eq(t.writes[1].from, "/src/a")
  eq(t.writes[2].from, "/src/sub/deep")
  eq(#app.focus:selected_items(), 0)
end
do
  local t = fixture{ count = 1 }
  local app = t.apps[work_id]
  for i = 1, 30 do
    table.insert(t.dirs["/src"], entry(("/src/item-%02d"):format(i)))
  end
  press(app, "\18")
  frame(app, 36, 12)
  press(app, " ") -- Mark sub separately and advance to a.
  local view = app.focus
  local first = view.index
  local page_size = view.visible
  press(app, "[6;2~")
  eq(view.index, first + page_size)
  eq(#view:selected_items(), page_size + 2)
  frame(app, 36, 12)
  app:handle("wheel_down", 3, 14)
  local visible = frame(app, 36, 12):match("^[^\n]*\n[^\n]*\n([^\n]*)")
  app:handle("shift_click", 3, 14)
  assert(visible:find(view:current().name, 1, true), "Shift click targets the visible row during scrolling")
  eq(#view:selected_items(), view.index)
  press(app, "[1;2H")
  eq(#view:selected_items(), 2, "Shift+Home reverses past the anchor")
  press(app, "[1;2B")
  eq(#view:selected_items(), 2, "The independent mark survived shrinking")
  press(app, "[1;2F")
  eq(#view:selected_items(), #view.rows)
  press(app, "[5;2~")
  eq(#view:selected_items(), #view.rows - view.visible)
  press(app, "[1;2H")
  press(app, "[B")
  press(app, "[B")
  press(app, "[1;2B")
  eq(#view:selected_items(), 4, "Ordinary navigation starts a separate range")
  app:handle("insert", "item-2")
  frame(app, 36, 12)
  press(app, "[1;2B")
  eq(#view:selected_items(), 6, "Shift+Down targets visible matches")
  eq(view.query, "item-2")
  press(app, "[1;2D")
  eq(view.search_field:selected_text(), "2", "Horizontal selection edits an active filter")
end

-- Alt+W chooses which Rex pane receives the next keystroke. Path fields
-- and confirmation buttons retain their ordinary, local Tab behavior.
do
  local t = fixture()
  local app, peer = t.apps[work_id], t.apps[server_id]
  for _, id in ipairs(t.order) do
    -- Rex labels each pane with its short ID; the strip leaves it out and Actions identifies it.
    assert(not frame(t.apps[id]):match("^[^\n]*" .. id:sub(-8)), "Keep the block ID out of the path strip")
    assert(t.apps[id].shortcuts.title:find(id:sub(-8), 1, true), "Name the pane in the shortcut data")
  end
  eq(table.concat(t.reads, " "), "/src /out /src ssh://user@box/src ssh://user@box/src", "Five independent startups")
  eq(format(t.targets[work_id].loc), "/src")
  -- Each header leads with the shared route badge: Local, or SSH → the host.
  local routes = {}
  for _, id in ipairs(t.order) do
    local first = frame(t.apps[id]):match("^[^\n]*")
    local loc = t.targets[id] and t.targets[id].loc
    if loc and loc.host then
      assert(first:find("SSH → " .. loc.host, 1, true), "SSH header names the route: " .. first)
      routes.ssh = true
    elseif loc then
      assert(first:find("Local", 1, true) and not first:find("SSH", 1, true), "Local header: " .. first)
      routes["local"] = true
    end
  end
  assert(routes.ssh and routes["local"], "The fixture covers a local and an SSH pane")
  eq(format(t.targets[server_id].loc), "ssh://user@box/src")
  eq(app.focus:current().name, "sub")
  eq(app.focus:counter(), "1/3")
  t.apps[t.focused]:handle("accelerator", "w")
  choose(app, server_id)
  eq(t.focused, server_id, "Alt+W requests native keyboard focus for the selected ID")
  press(t.apps[t.focused], " ")
  eq(peer.focus:selected_items()[1].name, "b")
  eq(#app.focus:selected_items(), 0, "Marks stay in the addressed pane")
  t.apps[t.focused]:handle("accelerator", "w")
  choose(peer, work_id)
  eq(t.focused, work_id, "Alt+W can focus any pane")
  press(app, "F2")
  frame(app)
  local field = page(app).focus
  press(app, "[Z")
  assert(page(app).focus ~= field, "Shift+Tab reaches the button from the path field")
  press(app, "\t")
  eq(page(app).focus, field, "Tab returns from the button to the field")
  eq(t.focused, work_id, "Field navigation retains native focus")
  app:handle("quit")
  frame(app)
  press(app, "[C")
  eq(app.focus:current().name, "sub")
  eq(format(t.targets[work_id].loc), "/src", "Expanding in place preserves the published root")
  press(app, "[C")
  eq(app.focus:current().name, "deep")
  press(app, " ")
  press(app, "[D")
  select_item(app, "deep")
  press(app, "[D")
  eq(app.focus:current().name, "sub")
  press(app, "[D")
  eq(#app.focus.rows, 3)
  eq(app.focus:selected_items()[1].path, "/src/sub/deep", "Folded child stays marked")
  assert(frame(app):find("1 marked · 1 hidden", 1, true))
  press(app, "\r")
  select_item(app, "deep")
  press(app, " ")
  select_item(app, "sub")
  press(app, "[13;5u")
  eq(format(t.targets[work_id].loc), "/src/sub", "Root here publishes the new directory")
  eq(peer.focus:selected_items()[1].name, "b")
  app:handle("backspace")
  eq(format(t.targets[work_id].loc), "/src")
  eq(app.focus:current().name, "sub", "Up restores departed directory selection")
  frame(app)
  local list
  for _, box in ipairs(app.boxes) do
    if box.node == app.focus then list = box end
  end
  assert(list, "Listing must receive mouse events")
  eq(app.focus:current().name, "sub")
  eq(#app.focus:selected_items(), 0)
  eq(#t.opened, 0)
  app:handle("click", list.y + 1, list.x + 8)
  app:handle("release", list.y + 1, list.x + 8)
  eq(app.focus:current().name, "a")
  app:handle("click", list.y + 1, list.x + 8)
  app:handle("release", list.y + 1, list.x + 8)
  eq(t.opened[1][1], "preview", "Double-click runs Enter")
  eq(t.opened[1][2], "/src/a")
  app:handle("click", list.y + 1, list.x + 2)
  eq(#app.focus:selected_items(), 1, "Click two-cell mark gutter")
  local marked_frame = frame(app)
  assert(marked_frame:find("✓ ", 1, true) and marked_frame:find("1 marked · 3 B in files", 1, true))
  assert(marked_frame:find("1 folder · 3 files · 10 B · 3 shown", 1, true))
  assert(not marked_frame:match("\n[^\n]*%[✓%][^\n]* a "))
  app:handle("click", list.y + 1, list.x + 4)
  eq(#app.focus:selected_items(), 1, "Click on the file icon leaves the mark intact")
  press(app, "\3")
  eq(t.clipboard, "/src/a")
  press(app, "F4")
  eq(t.opened[2][1], "edit")
  press(app, "\7")
  eq(t.opened[3][1], "info")
  path(app, "ssh://user@box/src")
  eq(app.focus:current().name, "b")
  eq(#app.focus:selected_items(), 0, "Same path on another host clears marks")
  press(app, "F9")
  assert(notice_text(app):find("folder"))
  press(app, "\3")
  eq(t.clipboard, "ssh://user@box/src/b")
  press(app, "\18")
  eq(t.reads[#t.reads], "ssh://user@box/src")
  press(app, "\25")
  frame(app)
  press(app, "[B")
  enter(app)
  eq(app.focus:counter(), "1/3", "History returns to local location")
  path(app, "/missing")
  assert(frame(app):find("unavailable"))
  eq(format(t.targets[work_id].loc), "/src", "Failed navigation keeps the published location")
  app:handle("quit")
  eq(app.focus:current().name, "sub", "Unreachable path keeps listing")
  path(app, "/alias")
  eq(format(t.targets[work_id].loc), "/src", "Publish the resolved location")
  press(app, "F9")
  eq(format(t.targets[work_id].loc), "/src/sub")
end

-- Both the disclosure arrow and all file operations use the selected tree row.
for _, width in ipairs({ 37, 100 }) do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app, width, 18)
  for _, box in ipairs(app.boxes) do
    if box.node == app.focus then
      app:handle("click", box.y, box.x + 4)
      app:handle("release", box.y, box.x + 4)
      break
    end
  end
  select_item(app, "deep")
  press(app, "\3")
  eq(t.clipboard, "/src/sub/deep")
  press(app, "\5")
  frame(app)
  app:handle("insert", "renamed")
  enter(app)
  accept(app)
  eq(t.writes[1].to, "/src/sub/renamed", "Rename stays inside the expanded folder")
  eq(app.focus:current().path, "/src/sub/renamed")
  press(app, " ")
  select_item(app, "sub")
  press(app, " ")
  select_item(app, "sub")
  press(app, "[D")
  press(app, "F5")
  choose(app, out_id)
  check_paths(app, 1, "/src/sub", "/out/sub")
  frame(app)
  app:handle("accelerator", "o")
  eq(#t.writes, 2, "The recursive transfer includes its marked child once")
  eq(#app.focus:selected_items(), 0, "A completed recursive transfer clears the included child mark")
end

-- A partial copy clears successes, keeps failures marked and names each failure.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  press(app, "[B")
  press(app, " ")
  press(app, "[2~")
  eq(#app.focus:selected_items(), 2)
  press(app, "F5")
  choose(app, server_id)
  check_paths(app, 1, "/src/a", "ssh://user@box/src/a")
  eq(#t.writes, 0)
  app:handle("quit")
  eq(#t.writes, 0, "Escape cancels copy after reviewing paths")
  press(app, "F5")
  choose(app, server_id)
  accept(app)
  eq(#t.writes, 2)
  eq(t.writes[1].to, "ssh://user@box/src/a")
  eq(#t.apps[server_id].focus.rows, 1, "Destination pane waits for its refresh event")
  eq(#t.inbox[mirror_id], 1, "Every view of the destination directory receives a refresh")
  eq(#t.inbox[other_work_id], 0, "Copy leaves other views of the source directory alone")
  eq(#t.inbox[out_id], 0, "No refresh to an unrelated pane")
  assert(deliver(t, server_id, "refresh", "/src", "ssh://user@box/src"), "Redraw after receiving a refresh")
  eq(#t.apps[server_id].focus.rows, 2, "Partial copy refreshes the destination")
  eq(t.apps[server_id].focus.rows[1].item.name, "a")
  local report = frame(app)
  assert(report:find("1 of 2 completed") and report:find("/src/b · Destination exists", 1, true))
  eq(t.dirs["ssh://user@box/src"][1].size, 99)
  app:handle("quit")
  eq(#app.focus:selected_items(), 1)
  eq(app.focus:selected_items()[1].name, "b")
  press(app, "F8")
  app:handle("quit")
  eq(#t.writes, 2, "Esc cancels deletion")
  press(app, "F8")
  accept(app)
  eq(t.writes[3].from, "/src/b")
  eq(#app.focus:selected_items(), 0)
  press(app, "F6")
  choose(app, server_id)
  assert(frame(app):match("╭─ Move files[^\n]*1 item"))
  accept(app)
  eq(t.writes[4].action, "move")
  eq(t.writes[4].to, "ssh://user@box/src/a")
  assert(frame(app):find("0 of 1 completed"))
end

-- A destination can move or close after the picker opens and again after the
-- confirmation opens. A second pane showing the same directory is never a substitute.
for _, change in ipairs({ "navigate", "close" }) do
  for _, stage in ipairs({ "picker", "confirmation" }) do
    local t = fixture()
    local app = t.apps[other_work_id]
    select_item(app, "a")
    press(app, " ")
    press(app, "F6")
    if stage == "confirmation" then choose(app, mirror_id) end
    if change == "close" then t.close(mirror_id) else path(t.apps[mirror_id], "file:///out") end
    if stage == "picker" then choose(app, mirror_id) else accept(app) end
    eq(#t.writes, 0, "Do not write after destination " .. change .. " during " .. stage)
    if stage == "confirmation" then
      local text = frame(app)
      assert(text:find("Destination unavailable", 1, true))
      assert(text:find("Files pane", 1, true), "Explain the stale destination")
      app:handle("quit")
    else
      assert(notice_text(app) and notice_text(app):lower():find("pane"), "Explain the stale destination")
    end
    eq(page(app), app)
    eq(app.focus:selected_items()[1].name, "a")
    eq(#t.inbox[server_id], 0, "Same-label, same-directory pane did not receive this transfer")
  end
end

-- Pick any recipient by full ID. A successful move refreshes every pane at
-- either touched location. A queued refresh follows its receiver's navigation.
do
  local t = fixture()
  local sender, dest = t.apps[other_work_id], t.apps[mirror_id]
  t.apps[t.focused]:handle("accelerator", "w")
  choose(t.apps[t.focused], other_work_id)
  eq(t.apps[t.focused], sender)
  select_item(sender, "a")
  press(sender, "F6")
  choose(sender, mirror_id)
  accept(sender)
  eq(t.writes[1].action, "move")
  eq(t.writes[1].from, "/src/a")
  eq(t.writes[1].to, "ssh://user@box/src/a")
  eq(#sender.focus.rows, 2)
  eq(#t.inbox[out_id], 0, "Unrelated directory received no refresh")
  eq(#t.inbox[other_work_id], 0, "Origin refreshed locally")
  for _, id in ipairs({ work_id, server_id, mirror_id }) do
    eq(#t.inbox[id], 1, "One refresh per affected pane")
    eq(t.inbox[id][1].source_id, other_work_id)
  end
  path(dest, "file:///src/sub")
  t.dirs["/src/sub"][2] = entry("/src/sub/just-arrived")
  deliver(t, mirror_id, "refresh", "/src", "ssh://user@box/src")
  eq(t.reads[#t.reads], "/src/sub")
  eq(dest.focus.rows[2].item.name, "just-arrived")
end

-- A compare is sent to the chosen duplicate, even if its twin shares the
-- exact label and location. A closed sender invalidates the pending event.
do
  local t = fixture()
  local sender, dest = t.apps[other_work_id], t.apps[mirror_id]
  press(sender, "F11")
  choose(sender, mirror_id)
  eq(#t.inbox[server_id], 0)
  eq(t.inbox[mirror_id][1].source_id, other_work_id)
  press(dest, " ")
  t.close(other_work_id)
  local reads = #t.reads
  eq(deliver(t, mirror_id, "compare", "/src", "ssh://user@box/src"), false)
  eq(#t.reads, reads, "Closed sender cannot be replaced by the pane still at /src")
  eq(dest.focus:selected_items()[1].name, "b")
end

-- Review all roots, including marked items no longer visible in the parent.
do
  local t = fixture()
  local app = t.apps[work_id]
  for i = 1, 7 do table.insert(t.dirs["/src"], entry("/src/file-" .. i)) end
  table.insert(t.dirs["/src/sub"], entry("/src/sub/.secret"))
  app:refresh("change")
  frame(app)
  select_item(app, "sub")
  press(app, " ")
  for i = 1, 7 do
    select_item(app, "file-" .. i)
    press(app, " ")
  end
  app:handle("text", "file-1")
  press(app, "F8")
  for _, size in ipairs({ { 8, 3 }, { 9, 4 }, { 10, 3 } }) do
    local dialog = frame(app, 60, size[1])
    local _, visible = dialog:gsub("file%-%d", "")
    eq(visible + 1, size[2], "Keep folder and file rows before spacing at height " .. size[1])
    eq(#t.writes, 0)
  end
  assert(frame(app, 50, 10):find("Permanent · 8 · Local", 1, true))
  enter(app)
  eq(#t.writes, 0, "Default action is Cancel")
  eq(app.focus.query, "file-1")
  eq(#app.focus:selected_items(), 8)
  press(app, "F8")
  assert(frame(app):find("including folder contents", 1, true))
  app:handle("last")
  assert(frame(app, 32, 7):find("file-7", 1, true))
  enter(app)
  eq(page(app):selected_value(), "/src/file-7")
  app:handle("quit")
  app:handle("first")
  enter(app)
  assert(frame(app):find(".secret", 1, true))
  eq(page(app):selected_value(), "/src/sub/deep")
  enter(app)
  eq(page(app):selected_value(), "/src/sub/deep")
  app:handle("quit")
  app:handle("quit")
  frame(app, 17, 4)
  app:handle("accelerator", "d")
  eq(#t.writes, 0, "Hidden Delete cannot fire")
  app:handle("quit")
  eq(#app.focus:selected_items(), 8)
  local remote = t.apps[server_id]
  frame(remote)
  press(remote, "F8")
  assert(frame(remote, 32, 8):find("Permanent · 1 · user@box", 1, true))
end

-- Editing prompts, single-item commands, sort, filtering and recursive results.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  app:handle("accelerator", "h")
  assert(not frame(app):find(".hidden", 1, true))
  press(app, "\8")
  assert(frame(app):find(".hidden", 1, true))
  app:handle("text", "a")
  eq(app.focus:current().name, "a")
  app:handle("accelerator", "w")
  choose(app, server_id)
  eq(t.apps[t.focused].focus.query, "", "Other pane has an independent filter")
  t.apps[t.focused]:handle("accelerator", "w")
  choose(t.apps[t.focused], work_id)
  eq(app.focus.query, "a")
  app:handle("quit")
  eq(app.focus.query, "")
  app:handle("text", "/")
  app:handle("insert", "deep")
  app:poll_source(math.huge)
  local results = frame(app)
  assert(results:find("sub/deep", 1, true))
  assert(results:find("Esc Back to filter", 1, true) and results:find("⌃R Refresh", 1, true))
  assert(not results:find("Esc Close", 1, true))
  eq(t.search[1], "/src")
  eq(t.search[2], "deep")
  eq(t.search[3], true)
  press(app, "F3")
  eq(t.opened[1][2], "/src/sub/deep")
  press(app, "[104;5u")
  app:poll_source(math.huge)
  eq(t.search[3], false)
  press(app, "\r")
  eq(t.opened[2][2], "/src/sub/deep")
  app:handle("quit")
  press(app, "\19")
  frame(app)
  press(app, "[B")
  press(app, "[B")
  enter(app)
  eq(app.focus.rows[2].item.name, "b", "Size descending after directories")
  select_item(app, "a")
  press(app, "\5")
  frame(app)
  app:handle("insert", "../other")
  enter(app)
  assert(frame(app):find("one file"))
  page(app).focus:handle("select_all")
  app:handle("insert", "quoted name'")
  enter(app)
  eq(#t.writes, 0)
  accept(app)
  eq(t.writes[1].to, "/src/quoted name'")
  for _, item in ipairs({ { "\14", "touch", "fresh" }, { "F7", "mkdir", "folder" } }) do
    press(app, item[1])
    frame(app)
    app:handle("insert", item[3])
    enter(app)
    accept(app)
    eq(t.writes[#t.writes].action, item[2])
    eq(t.writes[#t.writes].from, "/src/" .. item[3])
  end
  eq(app:binding("F1"), "palette")
  press(app, "\16")
  frame(app, 36, 8)
  app:handle("insert", "root")
  assert(frame(app):find("F9"))
  app:handle("quit")
  app:handle("quit")
  press(app, "F10")
  frame(app)
  app:handle("insert", "History")
  enter(app)
  assert(frame(app):find("Directory history"))
end

-- Quick compare fetches fresh metadata on both hosts. Failed reads keep the
-- previous marks. A filter on one side never makes a hidden match look absent.
do
  local t = fixture()
  local app = t.apps[work_id]
  local remote = t.dirs["ssh://user@box/src"]
  remote[#remote + 1] = entry("/src/sub", "file") -- kind differs
  remote[#remote + 1] = entry("/src/a", "file", 3)
  remote[#remote + 1] = entry("/src/only-remote", "file")
  frame(app)
  press(app, "F11")
  choose(app, server_id)
  eq(#app.focus:selected_items(), 2, "Kind and size differences")
  eq(app.focus:selected_items()[1].name, "sub")
  eq(app.focus:selected_items()[2].name, "b")
  assert(notice_text(app):find("Differences marked · 2", 1, true))
  eq(#t.apps[server_id].focus:selected_items(), 0, "Peer marks change on its own tick")
  assert(deliver(t, server_id, "compare", "/src", "ssh://user@box/src"), "Redraw the receiver's compare marks")
  eq(#t.apps[server_id].focus:selected_items(), 3, "Receiver includes the remote-only file")
  assert(notice_text(t.apps[server_id]):find("Differences marked · 3", 1, true))
  t.apps[server_id]:handle("text", "only-remote")
  remote[3].mtime = 42
  press(app, "F11")
  choose(app, server_id)
  assert(frame(app):find("Here 2 · There 3", 1, true))
  enter(app)
  eq(#app.focus:selected_items(), 2)
  press(app, "F11")
  choose(app, server_id)
  accept(app)
  eq(#app.focus:selected_items(), 3, "Timestamp-only difference")
  deliver(t, server_id, "compare", "/src", "ssh://user@box/src")
  eq(#t.apps[server_id].focus:selected_items(), 1, "Receiver marks only its own visible rows")
  eq(t.apps[server_id].focus:selected_items()[1].name, "only-remote")
  remote[3].mtime = 3
  press(app, "F11")
  choose(app, server_id)
  accept(app)
  eq(#app.focus:selected_items(), 2, "A receiver's filter never hides a matching file from the sender")
  deliver(t, server_id, "compare", "/src", "ssh://user@box/src")
  t.dirs["ssh://user@box/src"] = nil
  press(app, "F11")
  choose(app, server_id)
  accept(app)
  assert(notice_text(app):find("unavailable"))
  eq(#app.focus:selected_items(), 2, "Failed peer read preserves sender marks")
  eq(#t.apps[server_id].focus:selected_items(), 1)
  eq(#t.inbox[server_id], 0, "A failed comparison does not notify the peer")
  eq(#t.inbox[work_id], 0, "Receiver never echoes compare events")

  t.dirs["ssh://user@box/src"] = remote
  press(app, "F11")
  choose(app, server_id)
  accept(app)
  t.dirs["ssh://user@box/src/sub"] = { entry("/src/sub/another"), entry("/src/sub/deep") }
  path(t.apps[server_id], "/src/sub")
  select_item(t.apps[server_id], "deep")
  press(t.apps[server_id], " ")
  local reads = #t.reads
  eq(deliver(t, server_id, "compare", "/src", "ssh://user@box/src"), false, "Ignore the old destination")
  eq(#t.reads, reads, "A stale destination needs no directory reads")
  eq(#t.apps[server_id].focus:selected_items(), 1, "Stale comparison must leave the new directory's marks intact")
  eq(t.apps[server_id].focus:selected_items()[1].name, "deep")
end

-- An event's destination includes the host, even when the two paths match.
do
  local t = fixture()
  local origin, receiver = t.apps[work_id], t.apps[server_id]
  press(origin, "F11")
  choose(origin, server_id)
  path(receiver, "file:///src")
  select_item(receiver, "a")
  press(receiver, " ")
  deliver(t, server_id, "compare", "/src", "ssh://user@box/src")
  eq(receiver.focus:selected_items()[1].name, "a", "A new host invalidates the queued compare")
end

-- A delayed compare is valid only for the original pair of locations. Moving
-- the sender to another path or host discards it before either directory read.
for _, destination in ipairs({ "/src/sub", "ssh://user@box/src" }) do
  local t = fixture()
  t.dirs["/src/sub"] = { entry("/src/sub/b", "file", 99) }
  press(t.apps[server_id], " ")
  press(t.apps[work_id], "F11")
  choose(t.apps[work_id], server_id)
  accept(t.apps[work_id])
  path(t.apps[work_id], destination)
  local reads = #t.reads
  eq(deliver(t, server_id, "compare", "/src", "ssh://user@box/src"), false, "Ignore the old sender")
  eq(#t.reads, reads, "A stale sender needs no directory reads")
  eq(#t.apps[server_id].focus:selected_items(), 1)
  eq(t.apps[server_id].focus:selected_items()[1].name, "b", "Keep the receiver's original mark")
  eq(#t.inbox[work_id], 0, "A discarded event sends no reply")
end

local function open_hotlist(app)
  press(app, "F1")
  frame(app)
  app:handle("insert", "Hotlist")
  enter(app)
end

-- The hotlist belongs to one view, and remembers the location's host.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  open_hotlist(app)
  press(app, "F2")
  press(app, "F2")
  eq(#page(app).focus.items, 1, "Deduplicate current bookmark")
  app:handle("quit")
  path(app, "ssh://user@box/src")
  open_hotlist(app)
  press(app, "F2")
  eq(#page(app).focus.items, 2, "Both hosts can bookmark /src")
  app:handle("quit")
  path(app, "file:///src")
  open_hotlist(app)
  frame(app)
  press(app, "[B")
  enter(app)
  eq(app:selected_value(), "ssh://user@box/src/b")
  open_hotlist(app)
  press(app, "F8")
  eq(#page(app).focus.items, 1)
  eq(#t.writes, 0, "Removing a bookmark leaves the directory alone")
  local fresh = t.apps[server_id]
  frame(fresh)
  open_hotlist(fresh)
  eq(#page(fresh).focus.items, 0, "Independent view")
end

-- Persistent bookmarks are shared on the next open. A failed read keeps the
-- cached records; a failed write keeps the active filter and selected row.
do
  local remote = { label = "Remote source", loc = { host = "user@box", path = "/src" } }
  local cached, reads, writes = { remote }, 0, {}
  local read_error, write_error
  local places = {
    read = function()
      reads = reads + 1
      if read_error then return nil, read_error end
      return cached
    end,
    set = function(loc, saved)
      writes[#writes + 1] = { path = format(loc), saved = saved }
      if write_error then return nil, write_error end
      for i, item in ipairs(cached) do
        if format(item.loc) == format(loc) then
          if not saved then table.remove(cached, i) end
          return true
        end
      end
      if saved then cached[#cached + 1] = { label = format(loc), loc = loc } end
      return true
    end,
  }
  local t = fixture{ places = places }
  local app = t.apps[work_id]
  frame(app)
  eq(reads, 0, "Storage is lazy")
  open_hotlist(app)
  eq(reads, 1)
  eq(page(app).focus:current().label, "Remote source")
  app:handle("insert", "Remote")
  write_error = "Bookmark storage unavailable"
  press(app, "F2")
  eq(page(app).focus.query, "Remote")
  eq(#page(app).focus.items, 1)
  assert(frame(app):find(write_error, 1, true))
  press(app, "F8")
  eq(#page(app).focus.items, 1)
  eq(page(app).focus:current().label, "Remote source")
  eq(writes[2].path, "ssh://user@box/src")
  eq(writes[2].saved, false)
  assert(frame(app):find(write_error, 1, true))
  write_error = nil
  press(app, "F2")
  eq(#page(app).focus.items, 2)
  eq(page(app).focus:current().label, "/src")
  eq(writes[3].saved, true)
  eq(writes[3].path, "/src")
  app:handle("quit")

  local peer = t.apps[server_id]
  frame(peer)
  open_hotlist(peer)
  eq(#page(peer).focus.items, 2, "Second view reads the saved bookmark")
  press(peer, "F8")
  eq(#page(peer).focus.items, 1)
  read_error = "Bookmarks could not be read"
  open_hotlist(app)
  eq(#page(app).focus.items, 2, "Read failure preserves both cached entries")
  assert(frame(app):find(read_error, 1, true))
  app:handle("quit")
  read_error = nil
  open_hotlist(app)
  eq(#page(app).focus.items, 1, "Reopening sees peer removal")
  eq(page(app).focus:current().label, "/src")
  eq(reads, 4, "Exactly one read per hotlist opening")
end

-- The dialog opens before the bookmarks are read. A change made meanwhile is
-- not undone by the older read, and closing the dialog stops the read.
do
  local saved = { { label = "ssh://user@box/src", loc = { host = "user@box", path = "/src" } } }
  local places = {
    read = function(exec)
      local result = exec({ "places" })
      if not result.ok then return nil, result.stderr end
      local items = {}
      for i, item in ipairs(saved) do items[i] = item end
      return items
    end,
    set = function(loc) saved[#saved + 1] = { label = format(loc), loc = loc } return true end,
  }
  local t = fixture{ places = places }
  local app = t.apps[work_id]
  frame(app)
  local jobs = {}
  local function slow(target)
    target.host = { exec = { start = function()
      local job = {}
      function job:running() return not self.result and not self.killed end
      function job:kill() self.killed = true end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end } }
  end
  local push = app.push
  function app:push(dialog)
    if dialog.keys and dialog.keys.F8 == "forget" then slow(dialog) end
    return push(self, dialog)
  end
  local function turn() for _ = 1, 3 do page(app):poll_named() end end
  open_hotlist(app)
  turn()
  assert(#jobs == 1 and frame(app):find("Loading…", 1, true), "Opens before the bookmarks are there")
  press(app, "F2")
  turn()
  assert(jobs[1].killed and #jobs == 2, "Reads again after a change")
  jobs[2].result = { ok = true }
  turn()
  eq(#page(app).focus.items, 2)
  eq(page(app).focus:current().label, "/src", "Keeps the chosen bookmark")
  app:handle("quit")
  open_hotlist(app)
  turn()
  eq(#page(app).focus.items, 2, "Known bookmarks stay during a read")
  app:handle("quit")
  assert(jobs[3].killed, "Closing stops the read")
end

-- Archive destinations can be edited across hosts. The backend sees raw typed
-- locations after confirmation, and an archive collision preserves its marks.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  select_item(app, "a")
  press(app, " ")
  press(app, " ")
  app:handle("accelerator", "x")
  choose(app, server_id)
  assert(notice_text(app):find("single archive"))
  app:handle("accelerator", "a")
  choose(app, server_id)
  eq(page(app).focus.value, "ssh://user@box/src/src.tar.gz")
  enter(app)
  assert(frame(app):find("src.tar.gz", 1, true))
  enter(app)
  eq(#t.writes, 0, "Cancel is the default")
  app:handle("accelerator", "a")
  choose(app, server_id)
  enter(app)
  accept(app)
  eq(t.writes[1].action, "archive")
  eq(table.concat(t.writes[1].paths, " "), "/src/a /src/b")
  eq(t.writes[1].to, "ssh://user@box/src/src.tar.gz")
  deliver(t, server_id, "refresh", "/src", "ssh://user@box/src")
  eq(#app.focus:selected_items(), 0)
  select_item(app, "a")
  press(app, " ")
  app:handle("archive")
  choose(app, server_id)
  eq(page(app).focus.value, "ssh://user@box/src/a.tar.gz")
  app:handle("insert", "src.tar.gz")
  enter(app)
  accept(app)
  assert(frame(app):find("Destination exists", 1, true))
  app:handle("quit")
  eq(#app.focus:selected_items(), 1, "Failed archive retains mark")
  local peer = t.apps[server_id]
  select_item(peer, "src.tar.gz")
  peer:handle("accelerator", "x")
  choose(peer, work_id)
  eq(page(peer).focus.value, "/src/src")
  peer:handle("insert", "ssh://user@box/src/unpacked here")
  enter(peer)
  local review = frame(peer, 100, 20)
  assert(review:find("Custom path", 1, true) and not review:find("Local", 1, true), review)
  check_paths(peer, 1, "ssh://user@box/src/src.tar.gz", "ssh://user@box/src/unpacked here")
  frame(peer)
  press(peer, "F3")
  assert(frame(peer):find("file-two", 1, true))
  peer:handle("quit")
  frame(peer)
  peer:handle("accelerator", "e")
  eq(t.writes[3].from, "ssh://user@box/src/src.tar.gz")
  eq(t.writes[3].to, "ssh://user@box/src/unpacked here")
  eq(t.writes[3].action, "extract")
end

-- Hidden and filtered marks survive refresh. The count, confirmation rows and
-- actual copy jobs agree. Copy As retries the one remaining conflicting name.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  press(app, "\8")
  select_item(app, ".hidden")
  press(app, " ")
  select_item(app, "sub")
  press(app, " ")
  select_item(app, "b")
  press(app, " ")
  press(app, "\8")
  app:handle("insert", "nothing matches")
  press(app, "\18")
  assert(frame(app, 35, 16):find("3 marked · 3 hidden", 1, true))
  eq(#app.focus:selected_items(), 3)
  press(app, "F5")
  choose(app, server_id)
  local question = frame(app)
  assert(question:find("Copy files", 1, true) and question:find("3 items", 1, true) and question:find("sub/", 1, true), question)
  for i, name in ipairs({ "sub", ".hidden", "b" }) do
    check_paths(app, i, "/src/" .. name, "ssh://user@box/src/" .. name)
  end
  frame(app)
  app:handle("accelerator", "o")
  eq(#t.writes, 3)
  eq(t.writes[1].to, "ssh://user@box/src/sub")
  eq(t.writes[2].to, "ssh://user@box/src/.hidden")
  eq(t.writes[3].to, "ssh://user@box/src/b")
  app:handle("quit")
  assert(frame(app):find("1 marked · 1 hidden · 7 B in files", 1, true))
  app:handle("accelerator", "c")
  choose(app, server_id)
  local rename = frame(app, 90, 20)
  assert(rename:match("Copy As[^\n]*1 item") and rename:match("From[^\n]*│[^\n]*Destination"), rename)
  eq(page(app).focus.value, "ssh://user@box/src/b")
  app:handle("insert", "b copy")
  enter(app)
  eq(page(app), app, "Copy As finishes in the destination dialog")
  eq(#t.writes, 4)
  eq(t.writes[4].from, "/src/b")
  eq(t.writes[4].to, "ssh://user@box/src/b copy")
  eq(t.dirs["ssh://user@box/src"][1].size, 99, "Original destination remains intact")
  assert(not frame(app):find(" marked", 1, true))
end

-- A permission batch takes one octal string, names every target before
-- writing, and retains the failed mark. The same form handles a single retry.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  select_item(app, "a")
  press(app, " ")
  press(app, " ")
  press(app, "F10")
  frame(app)
  app:handle("insert", "Permissions")
  enter(app)
  assert(frame(app):find("-rw-------  /src/a", 1, true))
  app:handle("insert", "0788")
  enter(app)
  assert(frame(app):find("octal digits", 1, true))
  eq(#t.writes, 0)
  page(app).focus:handle("select_all")
  app:handle("insert", "0640")
  enter(app)
  local question = frame(app)
  assert(question:find("Set mode 0640 on 2 items?", 1, true))
  assert(question:find("/src/a", 1, true) and question:find("/src/b", 1, true))
  enter(app)
  eq(#t.writes, 0, "Cancel leaves modes untouched")
  t.chmod_failures["/src/b"] = "Permission denied"
  app:handle("accelerator", "p")
  app:handle("insert", "0640")
  enter(app)
  accept(app)
  eq(#t.writes, 2, "One mode for both marked items")
  eq(t.writes[1].from, "/src/a")
  eq(t.writes[1].mode, "0640", "Preserve octal string")
  assert(frame(app):find("/src/b · Permission denied", 1, true))
  app:handle("quit")
  eq(app.focus:selected_items()[1].name, "b")
  t.chmod_failures["/src/b"] = nil
  app:handle("accelerator", "p")
  app:handle("insert", "600")
  enter(app)
  accept(app)
  eq(t.writes[3].from, "/src/b")
  eq(t.writes[3].mode, "600")
  eq(#app.focus:selected_items(), 0)
end

-- Symlink uses the current row even with marks. Its default is on the
-- target's host, and the confirmation distinguishes new link and target.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app)
  select_item(app, "b")
  press(app, " ")
  select_item(app, "a")
  press(app, "F10")
  frame(app)
  app:handle("insert", "Create symlink")
  enter(app)
  eq(page(app).focus.value, "/src/a.link")
  app:handle("insert", "ssh://user@box/src/nope")
  enter(app)
  assert(frame(app):find("target’s host", 1, true))
  eq(#t.writes, 0)
  page(app).focus:handle("select_all")
  app:handle("insert", "/src/sub/link name")
  enter(app)
  local question = frame(app)
  assert(question:find("New link  /src/sub/link name", 1, true))
  assert(question:find("Target    /src/a", 1, true))
  eq(#t.writes, 0)
  accept(app)
  eq(t.writes[1].action, "symlink")
  eq(t.writes[1].to, "/src/sub/link name")
  eq(t.writes[1].from, "/src/a")
  eq(app.focus:selected_items()[1].name, "b", "Keep the existing batch selection")
  app = t.apps[server_id]
  path(app, "ssh://user@box/src")
  app:handle("accelerator", "l")
  eq(page(app).focus.value, "ssh://user@box/src/b.link")
  enter(app)
  accept(app)
  eq(t.writes[2].from, "ssh://user@box/src/b")
  eq(t.writes[2].to, "ssh://user@box/src/b.link")
end

-- Both panes can search concurrently. Each search page rejects late callbacks
-- after a query changes or the page closes, independent of the other pane.
do
  local t = fixture()
  local app, requests = t.apps[work_id], {}
  function t.fs.search_async(search_page, loc, query, hidden, done)
    requests[#requests + 1] = { page = search_page, loc = format(loc), query = query, hidden = hidden, done = done }
  end
  frame(app)
  path(app, "ssh://user@box/src")
  press(app, "\8")
  app:handle("text", "/")
  app:handle("insert", "old")
  app:poll_source(math.huge)
  eq(requests[1].page, app.source)
  eq(type(requests[1].page.read_async), "function")
  eq(requests[1].loc, "ssh://user@box/src")
  eq(requests[1].query, "old")
  eq(requests[1].hidden, true)
  app:handle("select_all")
  app:handle("insert", "new")
  app:poll_source(math.huge)
  eq(requests[2].query, "new")
  local peer = t.apps[other_work_id]
  frame(peer)
  peer:handle("text", "/")
  peer:handle("insert", "local")
  peer:poll_source(math.huge)
  eq(requests[3].loc, "/src")
  eq(requests[3].hidden, false)
  local other_match = entry("/src/local")
  eq(requests[3].done({ other_match }), true)
  local match = entry("/src/nested/new.lua", "link", 42)
  eq(requests[2].done({ match }), true)
  eq(requests[1].done({ entry("/src/late") }), false)
  local rows = frame(app)
  assert(rows:find("nested/new.lua ↗", 1, true) and rows:find("42 B", 1, true))
  eq(app.source:current(), match)
  eq(#t.search, 0, "Async provider bypasses synchronous search")
  enter(app)
  eq(t.opened[1][2], "ssh://user@box/src/nested/new.lua")
  press(app, "\t")
  app:handle("accelerator", "w")
  choose(app, other_work_id)
  eq(app.source, nil)
  eq(requests[2].done(nil, "late failure"), false)
  eq(peer.source:current(), other_match, "Late responses cannot replace peer search results")
  enter(peer)
  eq(t.opened[2][2], "/src/local")
end

-- A Rex focus change can leave a picker or an asynchronous search open in
-- the other pane. Navigation in either view preserves the other's viewport.
do
  local t = fixture()
  for i = 1, 40 do
    table.insert(t.dirs["/src"], entry(("/src/row-%02d"):format(i)))
  end
  local origin, receiver = t.apps[work_id], t.apps[other_work_id]
  press(origin, "\18")
  press(receiver, "\18")
  frame(origin, 60, 10)
  frame(receiver, 60, 10)
  press(origin, "[6~")
  frame(origin, 60, 10)
  local top, current = origin.focus.top, origin.focus:current()
  assert(top > 1, "Page Down scrolled the origin listing")
  origin:handle("accelerator", "w")
  choose(origin, other_work_id)
  eq(receiver.focus.top, 1)
  press(receiver, "F10")
  receiver:handle("insert", "History")
  eq(page(receiver).focus:current().label, "History")
  origin:handle("text", "/")
  origin:handle("insert", "deep")
  origin:poll_source(math.huge)
  eq(origin.source:current().name, "deep")
  eq(receiver.source, nil)
  eq(page(receiver).focus.query, "History", "Peer picker keeps its filter and selection")
  origin:handle("quit")
  eq(origin.focus.top, top)
  eq(origin.focus:current(), current)
end

-- Even with a single available destination the picker is explicit. Cancel
-- preserves the exact source cursor, marks, filter and filesystem.
for _, key in ipairs({ "F5", "F6" }) do
  local t = fixture{ count = 2 }
  local app = t.apps[work_id]
  app:handle("insert", "a")
  select_item(app, "a")
  press(app, "[2~")
  press(app, key)
  local picker = frame(app)
  assert(picker:find("Exports", 1, true) and picker:find("Enter path", 1, true), picker)
  enter(app) -- choose the only existing pane
  enter(app) -- default Cancel
  eq(page(app), app, "Cancel returns directly to the directory")
  eq(app.focus:current().name, "a")
  eq(app.focus:selected_items()[1].name, "a")
  eq(app.focus.query, "a")
  eq(#t.writes, 0)
  press(app, key)
  app:handle("quit")
  eq(page(app), app, "Escape cancels the picker")
  eq(#t.writes, 0)
end

-- Show a common directory once and count only items outside the viewport.
do
  local transfer = transfer_ui.new(ui, { format = format }, true)
  local app = ui.app{ body = ui.label{ text = "" } }
  local jobs = {}
  local function review()
    transfer.prompt(app, { source = { loc = { path = "/src" } }, jobs = jobs }, function() error("unexpected copy") end)
  end
  for i = 1, 26 do
    jobs[i] = { from = { path = "/src/app/node_modules/@pkg-" .. i }, directory = true }
  end
  review()
  assert(frame(app, 51, 17):match("From[^\n]*│[^\n]*Destination"), "Long paths still split at 51 columns")
  local small = frame(app, 90, 17)
  assert(small:find("/src/app/node_modules", 1, true) and small:find("@pkg-9/", 1, true), small)
  assert(small:find("… 17 more", 1, true) and not small:find("node_modules/", 1, true), small)
  local input = page(app).focus
  app:handle("page_down")
  local next_page = frame(app, 90, 17)
  assert(next_page:find("@pkg-10/", 1, true) and next_page:find("… 8 more", 1, true), next_page)
  eq(page(app).focus, input, "Paging keeps focus in the destination")
  app:handle("page_down")
  frame(app, 90, 17)
  app:handle("page_down")
  local last = frame(app, 90, 17)
  assert(last:find("@pkg-26/", 1, true) and last:find("17 above", 1, true), last)
  local tall = frame(app, 140, 50)
  assert(tall:find("@pkg-1/", 1, true) and tall:find("@pkg-26/", 1, true) and not tall:find(" more"), tall)
  eq(ui.width(tall:match("╭[^\n]*╮")), 100, "Copy width is capped")
  local narrow = frame(app, 50, 20)
  assert(narrow:match("@pkg%-26/.-↑ 17 above.-Destination"), narrow)
  app:handle("wheel_up", 8, 5)
  local scrolled = frame(app, 50, 20)
  assert(scrolled:match("@pkg%-15/.-↑ 14   … 3 more"), scrolled)
  eq(page(app).focus, input, "Wheel keeps focus in the destination")
  app:pop()
  for i = 27, 150 do jobs[i] = { from = { path = "/src/app/node_modules/file" .. i } } end
  review()
  local large = frame(app, 150, 110)
  local _, height = large:match("(╭.-╯)"):gsub("\n", "")
  eq(height + 1, 70, "Copy height is capped")
  assert(large:find("… 88 more", 1, true), large)
  app:pop()
  jobs = { { from = { path = "/src/app/lib/README" } }, { from = { path = "/src/app/library/README" } } }
  review()
  local mixed = frame(app, 110, 50)
  assert(mixed:find("lib/README", 1, true) and mixed:find("library/README", 1, true), mixed)
  eq(jobs[1].from.path, "/src/app/lib/README", "Display paths leave transfer sources intact")
end

-- F5/F6 and Actions share the same dialog. A custom destination is
-- independent of any Files peer. Both input widths keep the item count.
for _, test in ipairs({ { "F5", "Copy", "copy" }, { "F6", "Move", "move" } }) do
  for _, path in ipairs({ "/out", "ssh://user@box/src" }) do
    local t = fixture{ count = 1 }
    local app = t.apps[work_id]
    select_item(app, "a")
    press(app, test[1])
    local direct = frame(app, 100, 36)
    app:handle("quit")
    eq(#t.writes, 0)
    app:handle("palette")
    app:handle("insert", test[1])
    enter(app)
    eq(frame(app, 100, 36), direct, "Actions and shortcut open identical forms")
    for _, width in ipairs{ 25, 36, 49, 51, 80, 140 } do
      local card = frame(app, width, 22)
      assert(card:match("╭─ " .. test[2] .. " files[^\n]*1 item ╮") and not card:find("├─", 1, true), card)
      assert(card:find("Destination", 1, true) and card:find("Cancel", 1, true), card)
    end
    eq(page(app).focus.value, "")
    app:handle("insert", path)
    enter(app)
    eq(#t.new_panes, 0)
    eq(t.writes[1].action, test[3])
    eq(t.writes[1].to, path .. "/a")
    eq(#t.dirs["/src"], test[3] == "move" and 3 or 4)
  end
end

-- A typed copy destination never needs a Files pane. Alt+N in the
-- directory still explicitly opens a focused pane.
do
  local t = fixture{ count = 1 }
  local app = t.apps[work_id]
  select_item(app, "a")
  press(app, "F5")
  local card = frame(app)
  assert(card:find("Copy files", 1, true) and card:find("Destination", 1, true), card)
  eq(page(app).focus.value, "", "Start directly in the destination field when there are no peers")
  app:handle("insert", "/missing")
  enter(app)
  assert(frame(app):find("unavailable"))
  eq(#t.new_panes, 0, "Validate the directory before opening a native pane")
  page(app).focus:handle("select_all")
  app:handle("insert", "/out")
  enter(app)
  eq(#t.new_panes, 0)
  eq(t.focused, work_id)
  eq(t.writes[1].to, "/out/a")
  press(app, " ")
  app:handle("accelerator", "n")
  local focused = assert(t.new_panes[1])
  eq(focused.focus, true)
  eq(t.focused, focused.id)
  eq(format(t.targets[focused.id].loc), "/src")
  eq(#t.apps[focused.id].focus:selected_items(), 0, "New directory view starts with its own marks")
end

-- Entering a path explicitly is independent of any pane at that directory.
do
  local t = fixture()
  local app = t.apps[other_work_id]
  select_item(app, "b")
  press(app, "F5")
  frame(app)
  app:handle("insert", "Exports")
  eq(#page(app).focus.rows, 1)
  local choices = page(app).focus
  press(app, "\t")
  local new_button = page(app).focus
  assert(new_button ~= choices)
  press(app, "[Z")
  eq(page(app).focus, choices)
  press(app, "[B")
  eq(page(app).focus, new_button, "Down from the final filtered match focuses Enter path")
  enter(app)
  app:handle("insert", "/out")
  t.close(out_id)
  enter(app)
  eq(#t.new_panes, 0)
  eq(t.writes[1].from, "/src/b")
  eq(t.writes[1].to, "/out/b")
end

-- A different pane at exactly the same host/path is useful for navigation,
-- but copy, move and replace refuse a source that would overwrite itself.
for _, key in ipairs({ "F5", "F6", "replace" }) do
  local t = fixture()
  local app = t.apps[work_id]
  select_item(app, "a")
  if key == "replace" then app:handle("accelerator", "r") else press(app, key) end
  choose(app, other_work_id)
  eq(page(app), app, "Reject identical paths before showing a confirmation")
  assert(notice_text(app):find("same", 1, true))
  eq(#t.writes, 0)
end

-- Replace requires acceptance and targets the chosen host. The original
-- source survives, and other panes at the modified directory refresh.
do
  local t = fixture()
  local app = t.apps[other_work_id]
  select_item(app, "b")
  press(app, " ")
  app:handle("accelerator", "r")
  choose(app, mirror_id)
  local question = frame(app, 47, 14)
  assert(question:find("Replace", 1, true) and question:find("Cancel", 1, true), question)
  for _, h in ipairs({ 3, 4, 5 }) do
    local compact = frame(app, 38, h)
    assert(compact:find("Overwrite 1 · Local → user@box", 1, true), compact)
    assert(compact:find("Cancel", 1, true) and compact:find("Replace", 1, true), compact)
  end
  for _, size in ipairs({ { 38, 2 }, { 17, 7 } }) do
    frame(app, size[1], size[2])
    app:handle("accelerator", "r")
    eq(#t.writes, 0, "A hidden or clipped Replace button cannot commit")
  end
  enter(app)
  eq(#t.writes, 0, "Replace defaults to Cancel")
  eq(app.focus:selected_items()[1].name, "b")
  app:handle("accelerator", "r")
  choose(app, mirror_id)
  accept(app)
  eq(t.writes[1].action, "replace")
  eq(t.writes[1].from, "/src/b")
  eq(t.writes[1].to, "ssh://user@box/src/b")
  eq(t.dirs["ssh://user@box/src"][1].size, 7)
  eq(t.dirs["/src"][1].size, 7)
  eq(#t.inbox[server_id], 1)
  eq(#t.inbox[mirror_id], 1)
end

-- Every F10 row retains its label and shortcut with icons on or off. Search
-- matches both fields, and Enter runs the action in the pane owning the menu.
for _, icons in ipairs({ true, false }) do
  local t = fixture{ icons = icons }
  local app = t.apps[work_id]
  press(app, "F10")
  local menu = page(app).focus
  -- Fit the entire list, including group headings, before checking every key.
  local display = frame(app, 100, 2 * (#menu.lines + 7))
  for _, entry in ipairs(menu.items) do
    -- The palette card frames each row; read the text between its borders.
    local item, prefix = { label = entry.label, detail = entry.keys }
    for framed in display:gmatch("[^\n]+") do
      local line = framed:match("│(.*)│")
      local start = line and line:find(item.label, 1, true)
      if start and (item.detail == "" or line:gsub("%s+$", ""):sub(-#item.detail) == item.detail) then
        prefix = line:sub(1, start - 1):gsub("❯", "")
        break
      end
    end
    if not entry.item.reference then
      assert(prefix, "Missing action or shortcut: " .. item.label .. " " .. item.detail)
      eq(prefix:find("%S") ~= nil, icons, "Rendered icon for " .. item.label)
    end
  end
  app:handle("insert", "Ctrl+Enter")
  eq(menu:current().label, "Open as root")
  app:handle("clear")
  app:handle("insert", "rOot")
  eq(menu:current().label, "Open as root")
  app:handle("select_all")
  app:handle("insert", "F9")
  eq(#menu.rows, 1, "F10 can find an action by shortcut")
  eq(menu:current().label, "Open as root")
  assert(frame(app, 37, 12):find("F9", 1, true))
  enter(app)
  eq(t.targets[work_id].loc.path, "/src/sub")
end

do -- The widest sizes keep their unit in the detailed listing.
  local sizes = { 0, 1023, 1024 * 999.9, 1048474, 1048474 * 1024 }
  local t = fixture()
  for i, size in ipairs(sizes) do table.insert(t.dirs["/src"], entry("/src/size" .. i, "file", math.floor(size))) end
  local app = t.apps[work_id]
  frame(app, 110, 30)
  app:on_refresh()
  local screen = frame(app, 110, 30)
  for i, size in ipairs(sizes) do
    local row = screen:match("size" .. i .. "[^\n]*") or ""
    assert(row:find(" " .. ui.file_size(math.floor(size)) .. "  ", 1, true), "Size " .. i .. " in " .. row .. screen)
  end
end

-- Identical pane labels, locations and eight-character ID suffixes still give
-- distinct visible choices. The toolbar, destination table and confirmation
-- buttons all work with the mouse in a narrow or wide pane.
for _, size in ipairs({ { 42, false }, { 110, true } }) do
  local width, icons = size[1], size[2]
  local t = fixture{ icons = icons }
  local app = t.apps[work_id]
  select_item(app, "a")
  click_action(app, "palette", width, 16)
  app:handle("insert", "F5")
  local actions = frame(app, width, 16)
  local y = 0
  for line in (actions .. "\n"):gmatch("([^\n]*)\n") do
    y = y + 1
    local x = line:find("Copy", 1, true)
    if x and line:find("F5", 1, true) then
      app:handle("click", y, ui.width(line:sub(1, x - 1)) + 1)
      app:handle("release", y, ui.width(line:sub(1, x - 1)) + 1)
      break
    end
  end
  local picker = frame(app, width, 16)
  eq(picker:find("", 1, true) ~= nil, icons, "Picker respects the host icon setting")
  local choices = page(app).focus
  eq(#choices.rows, 4, "Picker omits only its own pane")
  for _, row in ipairs(choices.rows) do
    local id = row.item.id
    local visible = "#" .. id:sub(id == out_id and -8 or -9)
    assert(id ~= work_id and picker:find(visible, 1, true), picker)
  end
  app:handle("insert", "user@box")
  frame(app, width, 16)
  eq(#choices.rows, 2, "Search by host includes both matching Files panes")
  local row
  for i, choice in ipairs(choices.rows) do if choice.item.id == mirror_id then row = i end end
  assert(row, "Find the chosen duplicate")
  for _, box in ipairs(page(app).boxes) do
    if box.node == choices then
      eq(#t.writes, 0)
      app:handle("click", box.y + row, box.x + 1)
      app:handle("release", box.y + row, box.x + 1)
      break
    end
  end
  local confirmation = frame(app, width, 16)
  assert(confirmation:find("Copy files", 1, true) and confirmation:find("1 item", 1, true), confirmation)
  assert(confirmation:find("#" .. work_id:sub(-9), 1, true) and confirmation:find("#" .. mirror_id:sub(-9), 1, true), confirmation)
  eq(confirmation:find("", 1, true) ~= nil, icons, "Confirmation respects the host icon setting")
  eq(confirmation:find(ui.file_style{ file = true, name = "a" }.icon, 1, true) ~= nil, icons, "Manifest file icon")
  local _, y = confirmation:sub(1, assert(confirmation:find("[ Copy ]", 1, true))):gsub("\n", "")
  local line = ui.lines(confirmation, "\n", true)[y + 1]
  app:handle("click", y + 1, ui.width(line:sub(1, line:find("[ Copy ]", 1, true) - 1)) + 2)
  eq(t.writes[1].to, "ssh://user@box/src/a", "Clicked the transfer button")
end

-- View, refresh and hidden entries have independent keys and click targets.
do
  local t = fixture{ count = 1 }
  local app = t.apps[work_id]
  frame(app)
  press(app, "F3")
  eq(t.opened[1][1], "info")
  select_item(app, "a")
  for _, raw in ipairs({ "OR", "[R", "[13~", "[57366u" }) do eq(app:binding(raw), "preview") end
  click_action(app, "copy", 50)
  eq(t.clipboard, "/src/a", "Compact Copy uses the full path")
  local pasted
  app.host.block_id, app.host.args = "files", { work_block = "work" }
  app.host.session = {
    list_blocks = function() return { blocks = {
      { block_id = "files", window_id = "one", placement = "placed" },
      { block_id = "work", window_id = "one", placement = "placed", creator_name = "com.superlogical.terminal" },
    } } end,
    focus_block = function(target) eq(target.block_id, "work") end,
  }
  app.host.block = { call = function() return { foreground = { name = "sh" } } end }
  app.host.call = function(_, request) pasted = request.event.payload.text return true end
  click_action(app, "paste_work", 120)
  eq(pasted, "/src/a", "Send pastes the same path into the opening work pane")
  click_action(app, "preview", 50)
  eq(t.opened[2][1], "preview")
  eq(t.opened[2][2], "/src/a")
  eq(#t.reads, 1)
  press(app, "[114;5u")
  eq(#t.reads, 2)
  click_action(app, "hidden", 50)
  assert(table.concat(app:frame(50, 23)):find(ui.paint("1;" .. ui.theme.success, "⌃H"), 1, true))
  assert(frame(app, 50, 23):find("⌃H Hidden", 1, true))
  eq(app:binding("\127"), "backspace")
  eq(app:binding("[127u"), "backspace")
  eq(app:binding("F12"), nil)
end

-- A mouse-only user can reach the full menu from a narrow pane, even with
-- marks taking up footer space. Menu-only footer entries retain key bindings.
do
  local t = fixture()
  local app = t.apps[work_id]
  frame(app, 41, 12)
  press(app, " ")
  local narrow = frame(app, 50, 12)
  local function check_bar(text)
    local at = 1
    for _, label in ipairs({ "⌃P Actions", "Esc Close", "⌃C Copy",
        "⌃V Send", "/ Search", "⌃R Refresh", "↵ Open", "⌃G Info",
        "F3 View", "F4 Edit", "⌃H Hidden" }) do
      at = assert(text:find(label, at, true), "Missing or misplaced " .. label .. "\n" .. text)
    end
    assert(not text:find("F8 Delete", 1, true))
    for _, action in ipairs({ "copy", "paste_work", "info", "edit", "open", "hidden" }) do
      local found
      for _, hit in ipairs(app.footer_hits) do if hit.action == action then found = true end end
      assert(found, "Missing click target " .. action)
    end
  end
  check_bar(narrow)
  check_bar(frame(app, 140, 24))
  local full = {}
  for _, action in ipairs(ui.palette_items(app)) do if action.action then full[action.action] = action.label end end
  eq(full.copy, "Copy path")
  eq(full.paste_work, "Send to work pane")
  eq(full.info, "Properties")
  eq(full.hidden, "Show hidden files")
  for _, size in ipairs({ { 36, 18 }, { 128, 60 } }) do
    local w, h = size[1], size[2]
    app:handle("palette")
    local menu = page(app).focus
    for index, row in ipairs(menu.rows) do
      if row.item.item.action == "path" then menu:select(index) break end
    end
    local path = frame(app, w, h)
    assert(path:match("│ +│[^\n]*\n[^\n]*│ +Open a local or SSH path +│[^\n]*\n[^\n]*│ +│"),
      "Keep one blank row above and below the Path help in Files Actions\n" .. path)
    for _ = 1, #menu.sections do
      if menu:current().section == "Transfer" then break end
      app:handle("tab")
    end
    eq(menu:current().label, "Copy")
    local transfer = frame(app, w, h)
    assert(transfer:find("Copy", 1, true) and not transfer:find("%+%d+ more"))
    app:handle("down")
    eq(menu:current().label, "Move")
    assert(frame(app, w, h):find("Move", 1, true))
    app:handle("down")
    eq(menu:current().label, "Compare")
    app:handle("up")
    eq(menu:current().label, "Move")
    app:handle("quit")
  end
  eq(app:binding("F8"), "remove")
  for _, width in ipairs({ 37, 41, 50, 120 }) do
    click_action(app, "palette", width, 12)
    assert(frame(app, width, 12):find("Navigate", 1, true))
    app:handle("quit")
  end
  press(app, "\16")
  app:handle("insert", "Ctrl+H")
  assert(frame(app, 100, 48):find("Hidden", 1, true))
  eq(page(app).focus:current().item.checked, false, "Hidden is off in Actions")
  enter(app)
  press(app, "[112;5u")
  assert(frame(app, 100, 48):find("Hidden", 1, true))
  eq(page(app).focus:current().item.checked, true, "Recently used Hidden is on in Actions")
  app:handle("quit")
  press(app, "\8")
  press(app, "F9")
  assert(notice_text(app):find("folder"), "Compact footer keeps Root here binding")
  select_item(app, "sub")
  press(app, "F9")
  eq(t.targets[work_id].loc.path, "/src/sub")
  local wide = frame(app, 140, 24)
  for _, label in ipairs({ "Tab Views", "↑↓←→ Move", "Space Mark", "F3 Refresh", "F5 Copy", "F6 Move", "F7 New folder", "F9 Root", "F10 Actions", "F11 Compare" }) do
    assert(not wide:find(label, 1, true), "Secondary command leaked onto the footer " .. label)
  end
end

-- The directory and its authority fill their own pane at every width.
do
  local t = fixture()
  local deep = "/a/long/shared/team/directory/that/overflows/both/panels/exports"
  local east, west = "dev@east:2202", "dev@[::1]:2202"
  t.dirs["ssh://" .. east .. deep] = { entry(deep .. "/east-file") }
  t.dirs["ssh://" .. west .. deep] = { entry(deep .. "/west-file") }
  path(t.apps[work_id], "ssh://" .. east .. deep)
  path(t.apps[server_id], "ssh://" .. west .. deep)
  local function check_listing(app, host, filename, other_host, other_file)
    for _, width in ipairs({ 37, 80, 140 }) do
      local display = frame(app, width, 12)
      local header = display:match("^[^\n]*")
      assert(header:find(host, 1, true) and header:find("exports", 1, true), header)
      assert(display:find(filename, 1, true), display)
      eq(#app.focus.rows, 1, "Exactly one entry in the directory listing at width " .. width)
      eq(display:find(other_host, 1, true), nil, "No peer authority in this pane")
      eq(display:find(other_file, 1, true), nil, "No peer entries in this pane")
    end
  end
  check_listing(t.apps[work_id], east, "east-file", west, "west-file")
  check_listing(t.apps[server_id], west, "west-file", east, "east-file")
end

print(("Commander UI passed (%d checks plus frame and dialog assertions)"):format(checks))
