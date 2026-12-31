local ui = ui or dofile(rex.args.ui_path)
local viewer_panes = ui:viewer_panes(rex)
local note_id = ui.reload_state and ui.reload_state.note_id or rex.args.note_id
local is_editor = note_id ~= nil or rex.args.new_note == true
local keys = {
  F4 = "open", F8 = "delete_note", ["[57349u"] = "delete",
  ["\8"] = "new_home", ["[104;5u"] = "new_home",
  ["\18"] = "new_folder", ["[114;5u"] = "new_folder",
  ["\5"] = "rename", ["[101;5u"] = "rename",
}
local edit_keys = {
  F2 = "save",
  ["\19"] = "save",
  ["[115;5u"] = "save",
  ["[115;9u"] = "save",
  ["\26"] = "undo",
  ["[122;5u"] = "undo",
  ["\24"] = "discard",
  ["[120;5u"] = "discard",
  ["[1;9A"] = "document_start",
  ["[1;9B"] = "document_end",
}
local new_home = { "Ctrl+H", "New note in Home", short = "New home", action = "new_home", section = "Note", priority = 1 }
local new_folder = { "Ctrl+R", "New note in repo", short = "New repo", action = "new_folder", section = "Note", priority = 1 }
local hints = {
  { "Enter", "Open note", short = "Open", action = "open", section = "Note" },
  new_home, new_folder,
  { "F8", "Delete note", "danger", short = "Delete", action = "delete_note", section = "Note" },
  { "Ctrl+E", "Rename note", short = "Rename", action = "rename", section = "Note" },
}
local edit_hints = {
  { "↓", "Body", "accent" },
  { "F2", "Save", "success", action = "save" },
  { "Esc", "Save & close", "accent" },
}
local shortcuts = is_editor and {
  title = "Note editor",
  { section = "Editing" },
  { "↓", "Move from the title to the body, even when empty", short = "Go to body" },
  { "↑", "Return to the title from the first body row", short = "Go to title" },
  { "Click", "Place the cursor in the title or body", short = "Place cursor" },
  { "Enter", "Move to the body or insert a line break", short = "New line" },
  { "F2", "Save and keep editing", short = "Save", alias = "Ctrl+S" },
  { "Esc", "Save and close the editor pane", short = "Save and close" },
  { "Ctrl+X twice", "Discard edits when nothing is selected", short = "Discard edits", style = "danger" },
  { "⌘V", "Insert clipboard text or replace the selection", short = "Paste" },
  { "Ctrl+R", "Refresh and keep unsaved edits", short = "Refresh note" },
} or {
  title = "Notes",
  { section = "Add a note" },
  { "Ctrl+Space → Enter", "Capture selected text, then choose a title", short = "Capture selection" },
  { "Alt+Space", "Search “Add Note” to type a note or save clipboard text", short = "Add note" },
  { section = "Notes" },
  { "Enter", "Edit in a pane below the list", short = "Open note", alias = "F4 / Double-click" },
  { "Ctrl+H", "Open a new Home note in a pane" },
  { "Ctrl+R", "Open a new note in the work directory" },
  { "F8", "Confirm deletion of the selected note", short = "Delete note", alias = "Delete" },
  { "Ctrl+E", "Change the title and keep the body", short = "Rename note" },
  { section = "Navigation" },
  { "↑ ↓", "Move between notes", short = "Move up / down" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Go to the start or end of the list", short = "Start / end" },
  { "Wheel", "Move three rows" },
  { section = "Pane" },
  { "Ctrl+Space → n", "Toggle Notes" },
  { "Esc", "Close Notes" },
}

-- Home follows the configured Notes host. Folder follows the work pane.
-- An editor receives a snapshot so a later cd cannot redirect a save.
local home = { target = rex.args.path or "default", host = rex.args.store_host }
if home.host then
  local destination, port = ui.host.destination(home.host)
  if destination then
    home.where = { kind = "ssh", id = "ssh:" .. home.host, label = home.host, ssh = { dest = destination, port = port } }
    home.target = "default"
  end
end
local editor_store = rex.args.note_store or home
local grouped = not is_editor and not rex.args.path
local function folder_store(where)
  local dir = where.cwd
  if not dir or dir == "/" or not (dir:match("^/") or dir == "~" or dir:match("^~/")) then return end
  local folder = { target = "folder:" .. dir, directory = dir }
  if where.kind == "ssh" then
    if not where.ssh or where.via or not ui.host.destination(where.ssh.dest) then return end
    folder.host = where.ssh.dest
    folder.where = { kind = "ssh", id = where.id, ssh = where.ssh, label = where.label }
  elseif where.kind ~= "local" then return end
  return folder
end

local function store_run(store, op, stdin, exec)
  if not store then return nil, "Choose a work folder or switch to Home." end
  local backend = require("dot.backend")
  local target = { exec = rex.exec, host = ui.host, where = store.where, command_opts = { connect_timeout = 5 } }
  if exec then target = backend.through(target, exec) end
  return backend.run(target, "notes", { store.target, op },
    { stdin = stdin or "", timeout = store.where and 10 or 5 })
end

local function read_notes(group, exec)
  local store = group.store
  local inspect = store and (store.directory or store.target == "default")
  local result, err = store_run(store, inspect and "inspect" or "list", nil, exec)
  if not result or not result.ok then
    if inspect then group.git = "unknown" end
    return nil, err or (result and result.stderr ~= "" and result.stderr) or "Cannot read notes"
  end
  if not inspect then return result.stdout end
  local report = rex.json.decode(result.stdout)
  if type(report) ~= "table" or not report.path then return nil, "Cannot read notes" end
  -- A new Rex split can have a different XDG_DATA_HOME from this viewer.
  -- Pin Home to the path resolved by the backend on the storage host.
  if store.target == "default" then store.target = report.path end
  group.git = report.git
  return report.text
end

local message, expires
local editor = ui.document { title_hint = "Unnamed", placeholder = "Write a note…" }
local draft, discarding
if rex.args.new_note then draft = { text = "" } end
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

local git_icon = icons and ui.icon("git") or ""
local states = {
  outside = { git_icon .. "Outside Git", "muted" }, ignored = { git_icon .. "Git · Ignored", "success" },
  visible = { git_icon .. "Git · Not versioned", "warning" }, tracked = { git_icon .. "Git · Versioned", "info" },
  unknown = { git_icon .. "Git · Unknown", "warning" }, checking = { git_icon .. "Checking Git…", "muted" },
}
local personal = { id = "home", title = "Home", icon = ui.glyph("home"), store = editor_store,
  detail = home.host, git = rex.args.git_state }
local folder = { id = "folder", icon = ui.glyph("folder"), title = function(group, width)
  local dir = group.store and group.store.directory
  local room = math.min(math.floor(width * 0.4), width - ui.width(group.detail or "") - 16)
  if not dir or room < 4 then return "Folder" end
  local title = ui.text(dir)
  if ui.width(title) > room then title = title:match("([^/]+)/?$") or title end
  return "Folder · " .. ui.fit_tail(title, room)
end }
local groups = grouped and { folder, personal } or { personal }
local function group_of(item) return item.origin.directory and "folder" or "home" end
local no_notes = { title = "No notes yet", actions = {
  { new_home[1], "New in Home" }, { new_folder[1], "New in repo" },
} }
local list_width = 0
local collection = grouped and ui.grouped_list or ui.list
local list = collection {
  groups = grouped and groups or nil, group_of = grouped and group_of or nil,
  continuous = grouped, group_gap = grouped, scrollbar = grouped,
  id_of = grouped and function(item) return group_of(item) .. ":" .. item.id end or nil,
  empty = no_notes, hide_empty_groups = true, icons = icons,
  -- New and edited notes glow once when another pane or the capture action writes them.
  highlight_changes = function(item) return tostring(item.updated_at) .. "\0" .. item.text end,
  format = function(item)
    local title = item.text:match("^[^\r\n]*")
    local created, updated = dates(item)
    local detail
    if list_width >= 32 and (updated or created) then
      detail = (updated and pencil or calendar) .. " " .. stamp(updated or created, 10)
      if list_width >= 58 and created and updated
        and ui.local_time(created, "%Y-%m-%d") ~= ui.local_time(updated, "%Y-%m-%d") then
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
local editor_location = ui.status{ icons = icons }
local editing = ui.column{ editor_location, editor, metadata, second_line }
local function place(store)
  return store.host and ui.host.remote_place(store.host) or ui.host.here(rex)
end
local function destination(store, git)
  if not store.directory then return "Home" end
  return (git == "visible" or git == "tracked" or git == "ignored") and "Repo" or "Folder"
end

-- The optional preview sits beside the list on wide panes and stacks on narrower panes.
local details = not is_editor and ui.details_toggle(ui.preferences("notes"))
if details then shortcuts[#shortcuts + 1] = { "Ctrl+D", "Toggle preview" } end
local preview = ui.rich_text{ paragraphs = {}, word_wrap = true }
local browse = ui.split{
  master = list, detail = preview, toggle = details, ratio = 0.42, min_master = 36, min_detail = 30, breakpoint = "l",
  collapse = "below", min_height = 10,
  detail_height = function(_, h) return math.max(4, math.floor(h * 0.4)) end,
  on_select = function(_, item)
    if not item then preview:set_content({}) return end
    local title, body = ui.split_document(item.text)
    local paragraphs = {}
    for line in ((body or "") .. "\n"):gmatch("(.-)\r?\n") do paragraphs[#paragraphs + 1] = line end
    preview:set_content(ui.detail_document{ sections = {
      { title = title:find("%S") and title or "Unnamed", paragraphs = paragraphs },
    } })
  end,
}

local function date_segment(icon, label, value, width)
  return { text = label .. " " .. stamp(value, width - #label - 1), icon = icon }
end

local browser = browse
if not grouped then
  local location = ui.rule{ badge = function(w)
    return ui.host.badge(place(home), w, icons)
  end }
  browser = ui.column{ location, browse }
end
local app = ui.app {
  body = draft and editing or is_editor and ui.label{ text = "", style = "muted" } or browser,
  focus = draft and editor or not is_editor and list or nil,
  keys = is_editor and edit_keys or keys,
  footer_order = is_editor and ui.action_order{ open = false, "F2", "↓", "↑", "Enter" }
    or ui.action_order{ refresh = false, "Ctrl+H", "Ctrl+R", "F8", "Ctrl+E" },
  option_strip = details and ui.option_strip{ details } or nil,
  selection_value = function()
    local item = list:current()
    if draft or item then return draft and editor.body.value or body_of(item), "Note body is empty" end
  end,
  search = not is_editor and list or nil,
  shortcuts = ui.edit_shortcuts(shortcuts),
  bracketed_paste = true,
  counter = function(self)
    if not is_editor then return list:counter() end
    if not draft then return personal.error and "" or "Loading…" end
    return (dirty() and "● " or "") .. editor:counter(self.width)
  end,
  hints = function()
    if not draft then
      if is_editor then return { ui.close_hint } end
      if not list:current() then return { new_home, new_folder } end
      return hints
    end
    if editor.active == editor.title then
      edit_hints[1] = { "↓", "Body", "accent" }
    elseif editor.body:at_first_row() then
      edit_hints[1] = { "↑", "Title", "accent" }
    else
      edit_hints[1] = { "↵", "New line", "accent" }
    end
    return edit_hints
  end,
  message = function() return message or personal.error or folder.error end,
}

function app:on_layout(w, h)
  list_width, next_change = w, nil
  if grouped then
    local status = folder.store and states[folder.git or "checking"]
    folder.detail, folder.detail_style = status and status[1], status and status[2]
  end
  -- The preview pane replaces the in-list previews when it is beside the list.
  local header = grouped and 0 or 1
  local mode, master = ui.split_mode(browse, w, h - header, self)
  list.preview = mode == "hidden" and body_of or nil
  if mode == "side" then list_width = master end
  if not draft then return end
  editor.title.prefix = w >= 12 and note_icon .. " " or ""
  editor_location.hidden = h < 4
  if not editor_location.hidden then
    local dir, git = editor_store.directory, personal.git
    local status = dir and states[git or "checking"]
    editor_location.right = status and w >= ui.width(status[1]) + 13 and { status } or nil
    local width = w - (editor_location.right and ui.width(status[1]) + 1 or 0)
    local segments = {}
    local route = ui.host.segment(place(editor_store), width, icons)
    if route then segments[1] = route end
    segments[#segments + 1] = { text = destination(editor_store, git), icon = ui.glyph(dir and "folder" or "home") }
    if dir then
      local budget = width - (route and ui.width(route.text) + 5 or 0) - 12
      if budget >= 4 then segments[#segments + 1] = { text = ui.fit_tail(ui.text(dir), budget), tail = true } end
    end
    editor_location.segments = segments
    h = h - 1
  end
  local created, updated = dates(draft)
  metadata.hidden, second_line.hidden = true, true
  if not note_id or h < 5 or w < 20 then return end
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

local function note_label(store, item)
  if item then return ui.pane_title("📝 Note", list.format(item).label, store.host) end
  return ui.pane_title("📝 New note", destination(store, folder.git), store.host)
end

local function open_editor(store, item)
  local result, err = viewer_panes.open(note_label(store, item), {
    source_block = rex.args.source_block or rex.block_id,
    note_store = store, icons = icons, note_id = item and item.id, new_note = not item,
    git_state = store.directory and folder.git,
  })
  if not result then app.edit_notice = err or "Cannot open note editor" end
end

function list:on_open(item) open_editor(item.origin, item) end

local function combine()
  local items = {}
  for _, group in ipairs(groups) do
    for _, item in ipairs(group.items or {}) do items[#items + 1] = item end
  end
  list:set_items(items)
end

local function apply_notes(self, group, contents, err)
  group.error = nil
  if not contents then group.error = err return end
  if is_editor and not note_id then return end
  if contents == group.raw then return end
  local data = rex.json.decode(contents)
  if type(data) ~= "table" then
    group.error = "Cannot read Notes JSON"
    return
  end
  local selected
  for _, item in ipairs(data) do
    if type(item) ~= "table" or type(item.id) ~= "string" or type(item.text) ~= "string" then
      group.error = "Invalid entry in Notes JSON"
      return
    end
    item.origin = group.store
    if item.id == note_id then selected = item end
  end
  group.raw = contents
  if not is_editor then
    group.items = data
    combine()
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

-- Each store owns a cancellable read. A slow Home host cannot hold up Folder.
local function refresh_group(group, quiet)
  if not group.store or (quiet and app.readers and app.readers[group.id]) then return end
  app:effect(group.id, function(exec)
    apply_notes(app, group, read_notes(group, exec))
  end, { quiet = quiet })
end

function app:on_refresh(reason)
  if is_editor and not note_id and not editor_store.directory and editor_store.target ~= "default" then return end
  for _, group in ipairs(groups) do refresh_group(group, reason == "auto") end
end

list.source_search = {
  title = "Notes", label = function(item) return list.format(item).label end,
  copy = function(item) return item.text end, open = function(item) list:on_open(item) end,
  run = function(page, query, _, done)
    return page:effect("search", function(exec)
      for _, group in ipairs(groups) do
        if group.store then
          app:cancel_named(group.id)
          apply_notes(app, group, read_notes(group, exec))
        end
      end
      if #list.items == 0 and (personal.error or folder.error) then return done(nil, personal.error or folder.error) end
      return done(ui.match_items(list.items, query, list.search_text))
    end)
  end,
}

function app:on_tick(now)
  display_time = now
  return (next_change and now >= next_change) or false
end

app.auto_refresh = { every = 3, run = function(self)
  local old, other, err = personal.raw, folder.raw, personal.error or folder.error
  if not self.source then self:on_refresh("auto") end
  return personal.raw ~= old or folder.raw ~= other or (personal.error or folder.error) ~= err
end }

-- Notices: success and info expire; a warning holds the discard confirmation window.
local function notify(text, kind)
  expires = os.time() + 4
  app:notify(text, { kind = kind or "success", ttl = 4 })
end

local function write_note(store, item, text, exec)
  local payload, err = text
  if item then
    payload, err = rex.json.encode({ id = item.id, original = item.text, text = text })
    if not payload then return nil, err end
  end
  local result, failure = store_run(store, item and "edit" or "add", payload, exec)
  if not result or not result.ok then
    local reason = failure or (result and result.stderr or ""):gsub("%s+$", "")
    return nil, reason ~= "" and reason or "Cannot save note"
  end
  if item then return item.id end
  local id = (result.stdout or ""):match("%S+")
  if not id then return nil, "Missing new note ID" end
  return id
end

local function rename_note(item)
  local store = item.origin
  -- Preserve everything after the first line, including its exact line ending.
  local title = ui.split_document(item.text)
  local suffix = item.text:sub(#title + 1)
  local help
  if grouped then
    help = store.directory and ("Folder · " .. states[folder.git or "checking"][1] .. " · .rex/notes.json") or "Home"
  end
  app:prompt{
    help = help, title = "Rename note", label = "Title",
    value = title, placeholder = "Unnamed", verb = "Rename",
    run = function(work, value)
      value = value:match("^%s*(.-)%s*$")
      if value == "" then value = "Unnamed" end
      local text = value .. suffix
      local id, err = write_note(store, item, text, work.exec)
      if not id then return nil, err end
      app:refresh("change")
      return "Note renamed"
    end,
  }
end

local function save(closing)
  if not note_id and not editor.value:find("%S") then
    if closing then return true end
    message = "Enter a title or note text first"
    return false
  end
  if not dirty() then return true end
  if not editor.value:find("%S") then
    message = "Empty note. Ctrl+X twice to discard"
    return false
  end
  local id, err = write_note(editor_store, note_id and draft, editor.value)
  if not id then message = err return false end
  local changed_title = not note_id or ui.split_document(draft.text) ~= ui.split_document(editor.value)
  note_id, draft = id, { id = id, text = editor.value }
  if changed_title and not closing then viewer_panes.rename(note_label(editor_store, draft)) end
  app:refresh("change")
  return true
end

local function reload_note()
  if not note_id then app.closed = true return end
  editor:set(draft.text)
  personal.raw = nil
  app:refresh()
  if not personal.error and not app.closed then notify("Changes discarded") end
end

function app:on_key(action, y, x)
  if not action or action == "idle" then return false end
  local confirm = discarding and expires and os.time() < expires
  discarding, message, expires = nil, nil, nil
  local item = list:current()
  if draft and (action == "save" or action == "quit" or action == "close") then
    if save(action ~= "save") then
      if action == "save" then notify("Saved") else self.closed = true end
    end
  elseif draft and action == "confirm_discard" then
    if dirty() then
      self:confirm(note_id and "Discard changes and reload the saved note?" or "Discard this new note?", reload_note, { danger = true, verb = "Discard" })
    end
  elseif draft and action == "discard" then
    if not dirty() then return false end
    if confirm then
      reload_note()
    else
      discarding = true
      notify("Ctrl+X again to discard changes", "warning")
    end
  elseif draft and action == "tab" then
    editor:handle("tab")
  elseif draft and action == "open" and editor.active == editor.title then
    editor:handle("down")
  elseif not is_editor and (action == "new_folder" or action == "new_home") then
    local group = action == "new_folder" and folder or personal
    if not group.store then self:notify("Choose a work folder or use Home.", "warning") return true end
    open_editor(group.store)
  elseif item and action == "rename" then
    rename_note(item)
  elseif item and (action == "delete" or action == "delete_note") then
    local title = item.text:match("^[^\r\n]*")
    local name = title:find("%S") and "“" .. ui.fit_head(title, 60) .. "”" or "this untitled note"
    self:confirm("Delete " .. name .. "?", function()
      local result, err = store_run(item.origin, "delete", item.id)
      if result and result.ok then
        app:refresh("change")
        notify("Deleted " .. name)
      else
        message = err or (result and result.stderr) or "Cannot delete note"
      end
    end, { danger = true, verb = "Delete" })
  else
    return false
  end
  return true
end

-- Ctrl+P lists the commands with their keys.
if is_editor then
  function app:can_reload() return not dirty() end
  function app:reload_state() return { note_id = note_id } end
  app.actions = {
    { label = "Save", key = "F2", action = "save", section = "Note" },
    { label = "Undo", key = "Ctrl+Z", action = "undo", section = "Note" },
    { label = "Discard changes", key = "Ctrl+X twice", action = "confirm_discard", section = "Note",
      enabled = dirty, reason = "No unsaved changes" },
  }
end

if grouped then
  local function follow()
    app:end_source()
    app:cancel_named(folder.id)
    folder.store = folder_store(app.where)
    folder.items, folder.raw, folder.error, folder.git = nil, nil, nil, nil
    combine()
    refresh_group(folder)
  end
  if rex.args.work_block then
    ui.host.follow(app, { rex = rex, block = rex.args.work_block, on_change = follow, on_cwd = follow })
  end
  if not app.where or app.where.kind == "unreachable" then
    app.where = { kind = "local", id = "local" }
  end
  if app.where.kind == "local" and not app.where.cwd then app.where.cwd = rex.args.directory end
  folder.store = folder_store(app.where)
end
app:on_refresh()
app:run { id = is_editor and "note-editor" or "notes-view", app = "rex-notes" }
