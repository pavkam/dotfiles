local ui = ui or dofile(rex.args.ui_path)
local path = assert(rex.args.path)
local note_id = rex.args.note_id
local keys = {
  F4 = "open",
  ["\16"] = "paste_work",
  ["[112;5u"] = "paste_work",
  ["[57349u"] = "delete",
}
local edit_keys = setmetatable({
  F2 = "save", F4 = false,
  ["\19"] = "save",
  ["[115;5u"] = "save",
  ["[115;9u"] = "save",
  ["\26"] = "undo",
  ["[122;5u"] = "undo",
  ["\24"] = "discard",
  ["[120;5u"] = "discard",
  ["[1;9A"] = "document_start",
  ["[1;9B"] = "document_end",
}, { __index = keys })
local delete_hint = { "Del", "Delete", "danger", action = "delete" }
-- Edit is the primary action; Delete gives way before it on narrow footers.
local hints = { ui.keys_hint, ui.move_hint, { "F4", "&Edit", "success", action = "open", priority = 1 }, delete_hint,
  ui.refresh_hint, ui.close_hint }
local edit_hints = {
  ui.keys_hint,
  { "↓", "Body", "accent" },
  { "F2", "&Save", "success", action = "save" },
  { "Esc", "Save & close", "accent" },
  { "⌃Z", "Undo", "special" },
}
local shortcuts = {
  title = "Notes",
  { section = "Add a note" },
  { "Ctrl+Space → Enter", "Capture selected text, then choose a title" },
  { "Alt+Space", "Search “Add Note” to type a note or save clipboard text" },
  { section = "Notes" },
  { "F4", "Edit in a pane below the list", alias = "Enter / Double-click" },
  { "Ctrl+P", "Copy and paste into the work pane", alias = "Ctrl+V" },
  { "Delete", "Delete the selected note with an empty filter", style = "danger" },
  { "F3", "Refresh notes and keep unsaved edits" },
  { section = "Editing" },
  { "↓", "Move from the title to the body, even when empty" },
  { "↑", "Return to the title from the first body row" },
  { "Click", "Place the cursor in the title or body" },
  { "Enter", "Insert a line break in the body" },
  { "F2", "Save and keep editing", alias = "Ctrl+S" },
  { "Esc", "Save and close the editor pane" },
  { "Ctrl+X twice", "Discard edits when nothing is selected", style = "danger" },
  { "⌘V", "Insert clipboard text or replace the selection" },
  { section = "Navigation" },
  { "↑ ↓", "Move between notes or lines" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Go to the start or end of the list or line" },
  { "Wheel", "Move three rows" },
  { section = "Pane" },
  { "Ctrl+Space → n", "Toggle Notes in this tab" },
  { "F1", "Show or hide shortcuts" },
  { "Esc", "Close Notes from the list" },
}

-- The store runs the backend's notes module: here, or on the Tasks master
-- over SSH when store_host names it (docs/notes.md).
local store_host = rex.args.store_host
local store_where
if store_host and ui.host and ui.host.destination then
  local destination, port = ui.host.destination(store_host)
  if destination then
    store_where = { kind = "ssh", id = "ssh:" .. store_host, label = store_host, ssh = { dest = destination, port = port } }
  end
end
local remote_store = store_where ~= nil
local function store_run(op, stdin)
  return require("dot.backend").run({ exec = rex.exec, host = ui.host, where = store_where,
    command_opts = { connect_timeout = 5 } }, "notes", { store_where and "default" or path, op },
    { stdin = stdin or "", timeout = store_where and 10 or 5 })
end

local function read_notes()
  if remote_store then
    local result, err = store_run("list")
    if result and result.ok then return result.stdout end
    return nil, err or (result and result.stderr ~= "" and result.stderr) or "Cannot reach the Notes host"
  end
  local file, err, code = io.open(path, "r")
  if not file then
    -- Rex's Lua runtime can report the generic IO error number for missing files.
    if code == 2 or (err and err:match(": no such file or directory$")) then return "[]" end
    return nil, err
  end
  local raw, read_err = file:read("*a")
  file:close()
  return raw, read_err
end

local raw, message, expires, read_error
local editor = ui.document { title_hint = "Unnamed", placeholder = "Write a note…" }
local draft, discarding
local function dirty() return draft and draft.text ~= editor.value end
local function body_of(item)
  local _, body = ui.split_document(item.text)
  return body
end
local icons = rex.args.icons ~= false
local note_icon = icons and "" or "◇"
local calendar = icons and "" or "+"
local pencil = icons and "" or "✎"
local function note_time(value)
  if type(value) == "number" and value >= 0 and value < 253402300800 then
    return value
  end
end

-- Keep dates out of the editable text. A new note has one event until its first edit.
local function dates(item)
  local created, updated = note_time(item.created_at), note_time(item.updated_at)
  return created, updated ~= created and updated or nil
end

local display_time, next_change = os.time(), nil
local function stamp(value, width)
  if not value then return "—" end
  local text, due = ui.timestamp(value, { now = display_time, width = width })
  if due and (not next_change or due < next_change) then next_change = due end
  return text
end

local list_width = 0
local list = ui.list {
  empty = { title = "No notes yet", key = "Alt+Space", hint = "Add Note" },
  -- New and edited notes glow once when another pane or the capture action writes them.
  highlight_changes = function(item) return tostring(item.updated_at) .. "\0" .. item.text end,
  format = function(item)
    local title = item.text:match("^[^\r\n]*")
    local created, updated = dates(item)
    local detail
    if list_width >= 32 and (updated or created) then
      detail = (updated and pencil or calendar) .. " " .. stamp(updated or created, 10)
      if list_width >= 58 and created and updated and math.floor(created / 86400) ~= math.floor(updated / 86400) then
        detail = calendar .. " " .. stamp(created, 10) .. "   " .. detail
      end
    end
    return {
      label = title:find("%S") and title or "Unnamed",
      icon = note_icon, icon_style = "accent", detail = detail,
    }
  end,
  search_text = function(item) return (item.text:gsub("[\r\n]+", " ")) end,
  preview = body_of,
  preview_lines = 2,
  wheel_select = true,
}
local metadata, second_line = ui.status{ icons = icons }, ui.status{ icons = icons }
local editing = ui.column{ editor, metadata, second_line }

-- Wide panes show the selected note beside the list; medium ones keep the
-- two-line previews; compact (phone) panes stack the whole selected note under
-- a one-line-per-note list.
local preview = ui.rich_text{ paragraphs = {}, word_wrap = true }
local browse = ui.split{
  master = list, detail = preview, ratio = 0.42, min_master = 36, min_detail = 30, breakpoint = "l",
  collapse = "hidden", min_height = 10,
  detail_height = function(_, h) return math.max(4, math.floor(h * 0.4)) end,
  on_select = function(_, item)
    if not item then preview:set_content({}) return end
    local title, body = ui.split_document(item.text)
    local paragraphs = { { { title:find("%S") and title or "Unnamed", "title" } }, "" }
    for line in ((body or "") .. "\n"):gmatch("(.-)\r?\n") do paragraphs[#paragraphs + 1] = line end
    preview:set_content(paragraphs)
  end,
}

local function date_segment(icon, label, value, width)
  return { text = label .. " " .. stamp(value, width - #label - 1), icon = icon }
end

-- Where the shared store lives and how Notes reaches it: Local, SSH → the
-- Tasks master (the backend runs there over SSH) or Rex → host (a bundled viewer).
local store_place = ui.host and (remote_store and rex.args.store_host and ui.host.remote_place(rex.args.store_host)
  or ui.host.here(rex))
local location = ui.rule{ badge = function(w) return store_place and ui.host.badge(store_place, w, icons) end }
local app = ui.app {
  body = note_id and ui.label{ text = "Note unavailable", style = "muted" } or ui.column{ location, browse },
  focus = not note_id and list or nil,
  keys = note_id and edit_keys or keys,
  selection_value = function()
    local item = list:current()
    if draft or item then return draft and editor.body.value or body_of(item), "Note body is empty" end
  end,
  search = not note_id and list or nil,
  shortcuts = ui.edit_shortcuts(shortcuts),
  bracketed_paste = true,
  counter = function(self)
    if not note_id then return list:counter() end
    if not draft then return "" end
    return (dirty() and "● " or "") .. editor:counter(self.width)
  end,
  hints = function()
    if not draft then
      if note_id then return { ui.close_hint } end
      if not list:current() then return { { "Alt+Space", "Add Note", "accent", priority = 1 }, ui.close_hint } end
      return hints
    end
    if editor.active == editor.title then
      edit_hints[2] = { "↓", "Body", "accent" }
    elseif editor.body:at_first_row() then
      edit_hints[2] = { "↑", "Title", "accent" }
    else
      edit_hints[2] = { "↵", "New line", "accent" }
    end
    return edit_hints
  end,
  message = function() return message or read_error end,
}

function app:on_layout(w, h)
  list_width, next_change = w, nil
  -- The preview pane replaces the in-list previews when it is beside the list.
  browse.collapse = ui.compact(w) and list:current() and "below" or "hidden"
  local mode, master = ui.split_mode(browse, w, h - 1)
  list.preview = mode == "hidden" and body_of or nil
  if mode == "side" then list_width = master end
  if not draft then return end
  editor.title.prefix = w >= 12 and note_icon .. " " or ""
  local created, updated = dates(draft)
  metadata.hidden, second_line.hidden = true, true
  if h < 5 or w < 20 then return end
  local stacked = updated and w < 61 and h >= 6
  local width = updated and not stacked and w >= 47 and math.floor((w - 1) / 2) or w
  local first = date_segment(calendar, "Created", created, width)
  local last = updated and date_segment(pencil, "Updated", updated, width)
  metadata.hidden, metadata.segments = false, { first }
  if stacked then
    second_line.hidden, second_line.segments = false, { last }
  elseif last and w >= 47 then
    metadata.segments[2] = last
  elseif last then
    metadata.segments[1] = last
  end
end

function list:on_open(item)
  local command = ui.relaunch{
    source_block = rex.args.source_block or rex.block_id,
    path = path, store_host = store_host, icons = icons, note_id = item.id,
  }
  local result, err = rex.session.new_split{
    anchor_id = rex.block_id, direction = "vertical", side = "after", ratio = 0.45, focus = true,
    layout = { block = {
      flavor = "com.superlogical.terminal.shell", label = "Note editor",
      options = { command = command },
    } },
  }
  if not result then app.edit_notice = err or "Cannot open note editor" end
end

function app:on_refresh()
  read_error = nil
  local contents, err = read_notes()
  if not contents then
    read_error = err
    return
  end
  if contents == raw then return end
  local data = rex.json.decode(contents)
  if type(data) ~= "table" then
    read_error = "Cannot read Notes JSON"
    return
  end
  local selected
  for _, item in ipairs(data) do
    if type(item) ~= "table" or type(item.id) ~= "string" or type(item.text) ~= "string" then
      read_error = "Invalid entry in Notes JSON"
      return
    end
    if item.id == note_id then selected = item end
  end
  raw = contents
  if not note_id then
    list:set_items(data)
  elseif not selected then
    if dirty() then
      message = "Deleted elsewhere. Ctrl+C copies body"
    else
      self.closed = true
    end
  elseif not draft or selected.text ~= draft.text then
    if dirty() then
      message = "Changed elsewhere. Ctrl+C copies body"
    else
      draft = selected
      editor:set(draft.text)
      self.body, self.focus = editing, editor
    end
  else
    -- Refresh timestamps after a save without resetting the cursor or undo history.
    draft = selected
  end
end

list.source_search = {
  title = "Notes", label = function(item) return list.format(item).label end,
  copy = function(item) return item.text end, open = function(item) list:on_open(item) end,
  run = function(_, query, _, done)
    app:on_refresh()
    if read_error then return done(nil, read_error) end
    return done(ui.match_items(list.items, query, list.search_text))
  end,
}

-- Relative times ("5m ago") change on the minute without reading the store.
function app:on_tick(now)
  display_time = now
  if raw == nil and not read_error then
    self:on_refresh()
    return true
  end
  return (next_change and now >= next_change) or false
end

-- Re-read the store about once a second while active, less often when idle or hidden.
app.auto_refresh = { every = remote_store and 3 or 1, run = function(self)
  local old, err = raw, read_error
  self:on_refresh()
  return raw ~= old or read_error ~= err
end }

-- Notices: success and info expire; a warning holds the discard confirmation window.
local function notify(text, kind)
  expires = os.time() + 4
  app:notify(text, { kind = kind or "success", ttl = 4 })
end

local function save()
  if not dirty() then return true end
  if not editor.value:find("%S") then
    message = "Empty note. Ctrl+X twice to discard"
    return false
  end
  local payload, err = rex.json.encode({ id = draft.id, original = draft.text, text = editor.value })
  if not payload then
    message = err
    return false
  end
  local result, failure = store_run("edit", payload)
  if not result or not result.ok then
    message = failure or (result.stderr or "Cannot save note"):gsub("%s+$", "")
    return false
  end
  draft = { id = draft.id, text = editor.value }
  app:refresh("change")
  return true
end

function app:on_key(action)
  if not action or action == "idle" then return false end
  local confirm = discarding and expires and os.time() < expires
  discarding, message, expires = nil, nil, nil
  local item = list:current()
  if draft and (action == "save" or action == "quit" or action == "close") then
    if save() then
      if action == "save" then notify("Saved") else self.closed = true end
    end
  elseif draft and action == "discard" then
    if not dirty() then return false end
    if confirm then
      editor:set(draft.text)
      raw = nil
      self:on_refresh()
      if not read_error and not self.closed then notify("Changes discarded") end
    else
      discarding = true
      notify("Ctrl+X again to discard changes", "warning")
    end
  elseif draft and action == "tab" then
    editor:handle("tab")
  elseif not draft and item and action == "delete" then
    local result, err = store_run("delete", item.id)
    if result and result.ok then
      app:refresh("change")
      local title = item.text:match("^[^\r\n]*")
      notify("Deleted " .. (title:find("%S") and "“" .. ui.fit_head(title, 30) .. "”" or "note"))
    else
      message = err or result.stderr
    end
  else
    return false
  end
  return true
end

-- F10 lists the commands with their keys.
app.actions = function()
  if note_id then
    return { { label = "&Save", key = "F2", action = "save", section = "Note" },
      { label = "Discard changes", key = "Ctrl+X", action = "discard", section = "Note" } }
  end
  local some = function() return list:current() ~= nil end
  return {
    { label = "&Edit note", key = "F4", action = "open", section = "Note", enabled = some, reason = "No note selected" },
    { label = "Send to work pane", key = "Ctrl+P", action = "paste_work", section = "Note", enabled = some,
      reason = "No note selected" },
    { label = "Delete note", key = "Del", action = "delete", section = "Note", enabled = some, reason = "No note selected" },
    { label = "Refresh", key = "F3", action = "refresh", section = "Notes" },
  }
end

-- Show the notes (or the note being edited) on the first frame.
app:on_refresh()
app:run { id = note_id and "note-editor" or "notes-view", app = "rex-notes" }
