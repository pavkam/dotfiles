-- Local, one watcher per open viewer. Read the small source set directly:
-- no shell, timer process, mtime granularity or file handles kept across saves.
local ui, toolkit, modules, viewer, previous = ...
local lib, dir = toolkit:match("^(.*/)") or "./", viewer:match("^(.*/)") or "./"
local sources = {}
local function read(path)
  local file = io.open(path, "rb")
  if not file then return false end
  local text = file:read("*a")
  file:close()
  return text or false
end

local function track(path)
  if sources[path] ~= nil then return end
  -- A save during staging must still be detected by the new watcher.
  if previous and previous[path] ~= nil then sources[path] = previous[path]
  else sources[path] = read(path) end
  return true
end
track(viewer)
track(toolkit)
track(lib .. "ui/reload.lua")
for _, name in ipairs(modules) do track(lib .. "ui/" .. name .. ".lua") end
for _, name in ipairs(ui.sys.modules) do track(lib .. name:gsub("%.", "/") .. ".lua") end
local function discover()
  -- A stand-alone viewer can live alongside unrelated code. Watch its own
  -- file and the toolkit, and only enumerate dedicated plugin directories.
  if dir ~= rex.args.plugin_dir and not dir:match("/plugins/[^/]+/$") then return false end
  local listing = rex.block.call("com.superlogical.terminal", "list_dir", { path = dir, files = true })
  local added = false
  for _, entry in ipairs(listing and listing.entries or {}) do
    if entry.file and entry.name:match("^[%w_-]+%.lua$") and entry.name ~= "init.lua" then
      added = track(dir .. entry.name) or added
    end
  end
  return added
end
discover()
previous = nil

-- Let a draft, a pointer gesture, a dialog or an operation finish first.
local function ready(page)
  local focus = page.focus
  if page.closed or #page.pages > 0 or page.source or page.filter_prompt or page.operation
    or page.grab or page.search_drag then return false end
  if ui.saving(page) then return false end
  if focus and (focus.cell_editor or (type(focus.selection) == "function" and focus:selection())) then return false end
  if focus and focus.marked and next(focus.marked) then return false end
  if page.can_reload then return page:can_reload() end
  for _, box in ipairs(page.boxes) do
    local node = box.node
    if (node.editable and node.history and #node.history > 0) or (node.single_line and node.value ~= "")
      or (node.edits and #node.edits > 0) then return false end
  end
  return true
end

local function tabs(page)
  for _, box in ipairs(page.boxes) do
    if box.node.option_hints and box.node.select and box.node.items then return box.node end
  end
end

-- Let the new layout establish its own widgets before finding the matching
-- tab and focused collection. A tab change can switch the entire active app.
local function restore(previous, current, width, height)
  local page = current()
  page:frame(width, height)
  local before, after = tabs(previous), tabs(page)
  if before and after and before:current() then
    local function key(item)
      return type(item) == "table" and (item.id or item.key or item.label) or item
    end
    local selected = key(before:current())
    for i, item in ipairs(after.items) do
      if selected == key(item) and i ~= after.index then
        after:select(i)
        page = current()
        page:frame(width, height)
        break
      end
    end
  end
  local old, new = previous.focus, page.focus
  if old and old.save_position and new and new.restore_position then
    new:restore_position(old:save_position())
    page:frame(width, height)
  end
end

local function replace(root, page, width, height)
  local next_view, saved, args = {}, {}, rex.args
  for _, name in ipairs(ui.sys.modules) do saved[name] = package.loaded[name] end
  local function stage()
    local state = root.reload_state and root:reload_state(page) or {}
    -- Give the new toolkit fresh dot.* modules. On a failed load the running
    -- viewer must still see its original code, even for a later require().
    for _, name in ipairs(ui.sys.modules) do package.loaded[name] = nil end
    rex.args = {}
    for k, v in pairs(args) do rex.args[k] = v end
    local fresh = assert(loadfile(toolkit))()
    fresh.reload_state = state
    fresh.mount = function(app, current)
      next_view.root, next_view.current = app, current
    end
    -- Supply ui just as a bundled viewer does. A standalone script may
    -- unconditionally dofile the toolkit. Give it the same staged instance
    -- so its :run() cannot start a second terminal loop.
    local function load_local(path)
      if path == toolkit then return fresh end
      return dofile(path)
    end
    local source = assert(sources[viewer], "Cannot read " .. viewer)
    assert((loadstring or load)("local ui, dofile = ...; " .. source, "@" .. viewer))(fresh, load_local)
    fresh.mount, fresh.reload_state = nil, nil
    assert(next_view.root, "Viewer did not open")
    restore(page, next_view.current, width, height)
    next_view.watch = assert(fresh.watch_viewer(viewer, sources))
  end
  local ok, err = pcall(stage)
  if ok then return next_view end
  if next_view.root then pcall(function() next_view.root:shutdown(next_view.current()) end) end
  for _, name in ipairs(ui.sys.modules) do package.loaded[name] = saved[name] end
  rex.args = args
  local message = tostring(err):match("^[^\n]*"):gsub("^.-([^/]+%.lua[:%d])", "%1")
  page:notify("Reload failed" + ui.glyphs.sep + message, "error")
  page.needs_frame = true
end

local due, pending, failed = os.clock() + 1, false, false
return function(root, page, clock, width, height)
  if clock < due then return end
  due = clock + 1
  -- Reuse the refresh scheduler's visibility check. When a tab comes back
  -- into view its first scan sees all edits made while it was hidden.
  if page.refresh_state and page.refresh_state.hidden then return end
  -- A viewer can start referring to a new helper before its first save.
  local changed = failed and discover()
  for path, previous in pairs(sources) do
    local source = read(path)
    if source ~= previous then
      sources[path], changed = source, true
    end
  end
  if changed then
    -- Wait a beat for atomic replacement and saves spanning several files.
    pending, due = true, clock + 0.15
  elseif pending and ready(root) and (root == page or ready(page)) then
    pending = false
    local replacement = replace(root, page, width, height)
    failed = not replacement
    return replacement
  end
end
