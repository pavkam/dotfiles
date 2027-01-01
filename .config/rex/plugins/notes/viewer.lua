local ui = ui or dofile(rex.args.ui_path)
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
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
  { tostring(G.arrow_down), "Body", "accent" },
  { "F2", "Save", "success", action = "save" },
  { "Esc", "Save & close", "accent" },
}
local shortcuts = is_editor and {
  title = "Note editor",
  { section = "Editing" },
  { tostring(G.arrow_down), "Move from the title to the body, even when empty", short = "Go to body" },
  { tostring(G.arrow_up), "Return to the title from the first body row", short = "Go to title" },
  { "Click", "Place the cursor in the title or body", short = "Place cursor" },
  { "Enter", "Move to the body or insert a line break", short = "New line" },
  { "F2", "Save and keep editing", short = "Save", alias = "Ctrl+S" },
  { "Esc", "Save and close the editor pane", short = "Save and close" },
  { "Ctrl+X twice", "Discard edits when nothing is selected", short = "Discard edits", style = "danger" },
  { G.key_command .. "V", "Insert clipboard text or replace the selection", short = "Paste" },
  { "Ctrl+R", "Refresh and keep unsaved edits", short = "Refresh note" },
} or {
  title = "Notes",
  { section = "Add a note" },
  { "Ctrl+Space" + G.arrow_right + "Enter", "Capture selected text, then choose a title", short = "Capture selection" },
  { "Alt+Space", "Search “Add Note” to type a note or save clipboard text", short = "Add note" },
  { section = "Notes" },
  { "Enter", "Edit in a pane below the list", short = "Open note", alias = "F4 / Double-click" },
  { "Ctrl+H", "Open a new Home note in a pane" },
  { "Ctrl+R", "Open a new note in the work directory" },
  { "F8", "Confirm deletion of the selected note", short = "Delete note", alias = "Delete" },
  { "Ctrl+E", "Change the title and keep the body", short = "Rename note" },
  { section = "Navigation" },
  { G.arrow_up .. " " .. G.arrow_down, "Move between notes", short = "Move up / down" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Go to the start or end of the list", short = "Start / end" },
  { "Wheel", "Move three rows" },
  { section = "Pane" },
  { "Ctrl+Space" + G.arrow_right + "n", "Toggle Notes" },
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

-- True when a command was cut off, killed (128 and up) or lost its connection (255),
-- so nobody knows what it did. The backend answers with other codes. Without a
-- result it never ran.
local function unsure(result)
  return result ~= nil and not result.ok
    and (result.timed_out or result.code == nil or result.code < 0 or result.code >= 128) or false
end

local function store_run(exec, store, op, stdin, failure)
  local backend = require("dot.backend")
  local target = { host = ui.host, where = store.where, command_opts = { connect_timeout = 5 } }
  local result, err = backend.run(backend.through(target, exec), "notes", { store.target, op },
    { stdin = stdin or "", timeout = store.where and 10 or 5 })
  if result and result.ok then return result.stdout or "" end
  local reason = (err or result and result.stderr or ""):gsub("%s+$", "")
  return nil, reason ~= "" and reason or failure, result
end

local function inspect(exec, store)
  local text, err = store_run(exec, store, "inspect", nil, "Cannot read notes")
  if not text then return nil, err end
  local ok, report = pcall(rex.json.decode, text)
  if not ok or type(report) ~= "table" or not report.path then return nil, "Cannot read notes" end
  return report
end

-- The notes of a store, the path they are kept at and the Git state of a folder.
local function read_notes(exec, store)
  local report, err = inspect(exec, store)
  if not report then return nil, err end
  local ok, notes = pcall(rex.json.decode, report.text)
  if not ok or type(notes) ~= "table" then return nil, "Cannot read Notes JSON" end
  for _, note in ipairs(notes) do
    if type(note) ~= "table" or type(note.id) ~= "string" or type(note.text) ~= "string" then
      return nil, "Invalid entry in Notes JSON"
    end
  end
  return { path = report.path, git = report.git, notes = notes }
end

-- Writes note.text over note.original, which is nil for a new note. It can be
-- repeated after a lost reply: note.sent lists the texts of the same draft
-- whose reply never came. See backend/rexbackend/notes.py. The third result is
-- "refused" when a new note was not stored because the file has another revision
-- now, and "unsure" when there was no answer.
local function write_note(exec, store, note)
  local request, err = rex.json.encode{ id = note.id, original = note.original, text = note.text,
    sent = #note.sent > 0 and note.sent or nil, revision = note.revision }
  if not request then return nil, err end
  local done, why, result = store_run(exec, store, "edit", request, "Cannot save note")
  if done then return done end
  if result and result.code == 4 and (result.stdout or "") == "" then return nil, why, "refused" end
  return nil, why, unsure(result) and "unsure" or nil
end

-- A new note names the revision of the file it saw. When an earlier save of it
-- has an unknown result, a changed file can mean that it was stored and then
-- deleted, so only the user can decide to store it again.
local named -- the revision of the last try
local function create_note(exec, store, note, uncertain)
  local done, err, outcome
  for _ = 1, 3 do
    if not uncertain or not named then
      local report, why = inspect(exec, store)
      if not report then return nil, why end
      named = report.revision
    end
    note.revision = named
    done, err, outcome = write_note(exec, store, note)
    if outcome ~= "refused" then return done, err, outcome end
    named = nil
    if uncertain then
      return nil, "Notes changed. This note may have been saved and deleted. F2 saves it again"
    end
  end
  return nil, err
end

-- After a write without an answer: the stored text of the note, false when it is
-- gone, and nil when that cannot be read either.
local function stored_text(exec, store, id)
  local found = read_notes(exec, store)
  if not found then return nil end
  for _, note in ipairs(found.notes) do if note.id == id then return note.text end end
  return false
end

-- An ID that no other note has. There is no weaker source to fall back to.
local function new_note_id()
  local source = io.open("/dev/urandom", "rb")
  local bytes = source and source:read(16)
  if source then source:close() end
  if not bytes or #bytes ~= 16 then return nil, "Cannot make an ID for the new note" end
  return (bytes:gsub(".", function(byte) return ("%02x"):format(byte:byte()) end))
end

local message, expires
-- Writes without an answer. They stay on screen until a read shows what became of
-- them. Each one raises doubts, so a read tells whether it began after the last one.
local doubts, unconfirmed_save, unconfirmed_deletes = 0, nil, {}
local function same_store(a, b) return a.target == b.target and a.host == b.host end
-- Each note has one entry, the newest last.
local function drop_delete(item)
  for i = #unconfirmed_deletes, 1, -1 do
    local other = unconfirmed_deletes[i].item
    if other.id == item.id and same_store(other.origin, item.origin) then table.remove(unconfirmed_deletes, i) end
  end
end
local function delete_message()
  local newest = unconfirmed_deletes[#unconfirmed_deletes]
  if #unconfirmed_deletes < 2 then return newest and newest.text end
  local names = {}
  for i, lost in ipairs(unconfirmed_deletes) do names[i] = lost.item.name end
  return ("Couldn't confirm %d deletes: %s"):format(#names, table.concat(names, ", "))
end
local editor = ui.document { title_hint = "Unnamed", placeholder = "Write a note…" }
-- draft is the note as it is known to be stored. note_id is nil until a new note is.
local draft, discarding
if rex.args.new_note then draft = { text = "" } end
-- Texts on their way to the store or without a reply, the newest last. Any of
-- them may be stored. Dropping an old one can only make a save ask more often.
local sent, sent_limit, fresh_id, save_note = {}, 8, nil, nil
local function without(texts, text)
  local rest = {}
  for _, entry in ipairs(texts) do if entry ~= text then rest[#rest + 1] = entry end end
  return rest
end
local function remember(texts, text)
  local rest = without(texts, text)
  rest[#rest + 1] = text
  while #rest > sent_limit do table.remove(rest, 1) end
  return rest
end
local function dirty() return draft and (draft.text ~= editor.value or #sent > 0) end
local function body_of(item)
  local _, body = ui.split_document(item.text)
  return body
end
local icons = rex.args.icons ~= false
local icon_set = icons and "nerd" or "unicode"
local note_icon = G.note:text(icon_set)
local calendar = G.calendar:text(icon_set)
local pencil = G.note_pencil:text(icon_set)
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
  outside = { git_icon .. "Outside Git", "muted" }, ignored = { git_icon .. ("Git" + G.sep + "Ignored"), "success" },
  visible = { git_icon .. ("Git" + G.sep + "Not versioned"), "warning" }, tracked = { git_icon .. ("Git" + G.sep + "Versioned"), "info" },
  unknown = { git_icon .. ("Git" + G.sep + "Unknown"), "warning" }, checking = { git_icon .. "Checking Git…", "muted" },
}
local personal = { id = "home", title = "Home", icon = ui.glyph("home"), store = editor_store,
  detail = home.host, git = rex.args.git_state }
local folder = { id = "folder", icon = ui.glyph("folder"), title = function(group, width)
  local dir = group.store and group.store.directory
  local room = math.min(math.floor(width * 0.4), width - ui.width(group.detail or "") - 16)
  if not dir or room < 4 then return "Folder" end
  local title = ui.text(dir)
  if ui.width(title) > room then title = title:match("([^/]+)/?$") or title end
  return "Folder" + G.sep + ui.fit_tail(title, room)
end }
local groups = grouped and { folder, personal } or { personal }
-- A group waits for its host or its first answer.
local function waiting(group) return group.waiting end
folder.loading, personal.loading = waiting, waiting
local function group_of(item) return item.origin.directory and "folder" or "home" end
local no_notes = { title = "No notes yet", actions = {
  { new_home[1], "New in Home" }, { new_folder[1], "New in repo" },
} }
-- A store that could not be read may hold notes.
local function nothing_shown()
  local unread, read = false, false
  for _, group in ipairs(groups) do
    if group.items then read = true elseif group.error then unread = true end
  end
  if not unread then return no_notes end
  return { title = read and "Some notes are unavailable" or "Notes unavailable", hint = "Trying again" }
end
local list_width = 0
local collection = grouped and ui.grouped_list or ui.list
local list = collection {
  groups = grouped and groups or nil, group_of = grouped and group_of or nil,
  continuous = grouped, group_gap = grouped, scrollbar = grouped,
  id_of = grouped and function(item) return group_of(item) .. ":" .. item.id end or nil,
  empty = function(_, query) return query == "" and nothing_shown() or nil end,
  hide_empty_groups = true, icons = icons,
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
  return store.host and ui.host.remote_place(store.host) or ui.host.here()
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
  footer_order = is_editor and ui.action_order{ open = false, "F2", tostring(G.arrow_down), tostring(G.arrow_up), "Enter" }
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
    return (dirty() and G.dirty:pad() or "") .. editor:counter(self.width)
  end,
  hints = function()
    if not draft then
      if is_editor then return { ui.close_hint } end
      if not list:current() then return { new_home, new_folder } end
      return hints
    end
    if editor.active == editor.title then
      edit_hints[1] = { tostring(G.arrow_down), "Body", "accent" }
    elseif editor.body:at_first_row() then
      edit_hints[1] = { tostring(G.arrow_up), "Title", "accent" }
    else
      edit_hints[1] = { tostring(G.key_enter), "New line", "accent" }
    end
    return edit_hints
  end,
  message = function()
    return message or not save_note.pending and unconfirmed_save or delete_message()
      or personal.error or folder.error
  end,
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
  if item then return ui.pane_title(G.memo + "Note", list.format(item).label, store.host) end
  return ui.pane_title(G.memo + "New note", destination(store, folder.git), store.host)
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

local touched = false
local function combine()
  local items = {}
  for _, group in ipairs(groups) do
    for _, item in ipairs(group.items or {}) do items[#items + 1] = item end
  end
  list:set_items(items)
  -- Folder comes first, but its host can answer last. Until a key or a click, the first note is selected.
  if not touched then list:select(1) end
end

-- The note is known to be stored with this text. What was typed since then stays unsaved.
local function confirm_stored(note, on_the_way)
  local renamed = not note_id or ui.split_document(draft.text) ~= ui.split_document(note.text)
  note_id, draft, message, unconfirmed_save = note.id, note, nil, nil
  sent = on_the_way and on_the_way ~= note.text and { on_the_way } or {}
  if renamed and not app.closed then viewer_panes.rename(note_label(editor_store, draft)) end
end

-- Notices: success and info expire; a warning holds the discard confirmation window.
local function notify(text, kind)
  expires = os.time() + 4
  app:notify(text, { kind = kind or "success", ttl = 4 })
end

-- Compares what the store holds with the draft.
local function examine(answer)
  local id, found = note_id or fresh_id, nil
  for _, note in ipairs(answer.notes) do if note.id == id then found = note end end
  local lost = unconfirmed_save and answer.doubts == doubts
  if found and draft and found.text ~= draft.text and #without(sent, found.text) < #sent then
    -- The reply was lost, but the text arrived.
    if lost and not app.closed then notify("Saved") end
    confirm_stored(found, save_note.pending and save_note.text or nil)
  elseif save_note.pending then
    return -- this read can be older than the save, whose end reads again
  elseif not found then
    if not note_id then
      if lost then unconfirmed_save = "Couldn't confirm the save. The note isn't stored yet" + G.sep + "F2 saves again" end
      return
    end
    unconfirmed_save = nil
    if dirty() then message = "Deleted elsewhere. Ctrl+C copies body" else app.closed = true end
  elseif draft and found.text == draft.text then
    draft = found -- only its times can be new, so the cursor and undo history stay
    if lost then unconfirmed_save = "Couldn't confirm the save. The stored note is unchanged" + G.sep + "F2 saves again" end
  elseif dirty() then
    unconfirmed_save = nil
    message = "Changed elsewhere. Ctrl+C copies body"
  else
    draft = found
    editor:set(draft.text)
    app.body, app.focus = editing, editor
  end
end
local function examine_again()
  local result = app:observed(personal.id)
  if result and result.data and not result.error then examine(result.data) end
end

local function still_here(item)
  return ("Couldn't confirm the delete. " .. item.name .. " is still here") + G.sep + "F8 tries again"
end
-- A read that began after a delete without an answer shows what became of it.
local function settle_delete(origin, answer)
  local stored, gone = {}, {}
  for _, note in ipairs(answer.notes) do stored[note.id] = true end
  for _, lost in ipairs(unconfirmed_deletes) do
    if answer.doubts >= lost.doubts and same_store(origin, lost.item.origin) then
      if stored[lost.item.id] then lost.text, lost.seen = still_here(lost.item), true
      else gone[#gone + 1] = lost.item end
    end
  end
  local names = {}
  for i, item in ipairs(gone) do
    drop_delete(item)
    names[i] = item.name
  end
  if #names > 0 then notify("Deleted " .. table.concat(names, ", ")) end
end

-- Each group reads its own store, so a slow Home host cannot hold up Folder.
local function group_query(group)
  local store = group.store
  return { key = { "notes", store.where and store.where.id or "local", store.target }, stale = 3, every = 3,
    fetch = function(exec)
      local before = doubts
      local found, err = read_notes(exec, store)
      if found then found.doubts = before end
      return found, err
    end }
end

local function follow_group(group)
  group.items, group.error, group.git, group.origin = nil, nil, nil, nil
  group.waiting = group.store ~= nil or group == folder and app.where.kind == "pending"
  if not group.store then app:unobserve(group.id) return end
  local store = group.store
  if is_editor then group.git = rex.args.git_state end
  app:observe(group.id, group_query(group), function(found, result)
    group.error, group.waiting = result.error, false
    if not found then
      if store.directory then group.git = "unknown" end
      if not is_editor then combine() end
      return
    end
    group.git = found.git
    -- Home is pinned to the path its host resolved, since a new Rex split can
    -- have another XDG_DATA_HOME. The answer and the store are shared: copy them.
    local origin = {}
    for name, value in pairs(store) do origin[name] = value end
    if store.target == "default" then origin.target = found.path end
    group.origin = origin
    if is_editor then
      editor_store = origin
      if not result.error then examine(found) end
      return
    end
    if not result.error then settle_delete(origin, found) end
    group.items = {}
    for i, note in ipairs(found.notes) do
      local item = { origin = origin }
      for name, value in pairs(note) do item[name] = value end
      group.items[i] = item
    end
    combine()
  end)
end

list.source_search = {
  title = "Notes", label = function(item) return list.format(item).label end,
  copy = function(item) return item.text end, open = function(item) list:on_open(item) end,
  gone = "Note is no longer available",
  rows = function()
    local problem, loading
    for _, group in ipairs(groups) do
      problem, loading = problem or group.error, loading or group.waiting
    end
    return (#list.items > 0 or not loading) and list.items or nil, problem
  end,
}

function app:on_tick(now)
  display_time = now
  return (next_change and now >= next_change) or false
end

local function rename_note(item)
  local store = item.origin
  -- Preserve everything after the first line, including its exact line ending.
  local title = ui.split_document(item.text)
  local suffix = item.text:sub(#title + 1)
  local help
  local tried = {}
  if grouped then
    help = store.directory and ("Folder" + G.sep + states[folder.git or "checking"][1] + G.sep + ".rex/notes.json") or "Home"
  end
  app:prompt{
    help = help, title = "Rename note", label = "Title",
    value = title, placeholder = "Unnamed", verb = "Rename",
    run = function(work, value)
      value = value:match("^%s*(.-)%s*$")
      if value == "" then value = "Unnamed" end
      local text = value .. suffix
      local before = without(tried, text)
      tried = remember(tried, text)
      local done, err, outcome = write_note(work.exec, store,
        { id = item.id, original = item.text, text = text, sent = before })
      -- Look instead of sending it again.
      if outcome == "unsure" then
        done, err = stored_text(work.exec, store, item.id) == text, "Couldn't confirm the rename" + G.sep + err
      end
      ui.queries(app.host):invalidate{ "notes" }
      if not done then return nil, err end
      return "Note renamed"
    end,
  }
end

save_note = app:mutation{
  scope = "notes", invalidates = { { "notes" } },
  run = function(exec, text)
    -- Look at the draft only now: a save before this one may have changed it.
    local before, uncertain = without(sent, text), #sent > 0
    sent, save_note.text = remember(sent, text), text
    local done, err, outcome
    if note_id then
      done, err, outcome = write_note(exec, editor_store,
        { id = note_id, original = draft.text, text = text, sent = before })
    else
      done, err, outcome = create_note(exec, editor_store, { id = fresh_id, text = text, sent = before }, uncertain)
    end
    if outcome ~= "unsure" then return done, err end
    doubts = doubts + 1
    unconfirmed_save = "Couldn't confirm the save" + G.sep + err
    return nil, unconfirmed_save
  end,
  on_success = function(_, text)
    confirm_stored{ id = note_id or fresh_id, text = text,
      created_at = draft.created_at, updated_at = draft.updated_at }
    if not app.closed then notify("Saved") end
  end,
  on_error = function(err)
    message = nil
    local lost = err == unconfirmed_save
    examine_again() -- a read that came during the save was left alone
    if not lost then message = message or err end
  end,
}

-- True when a save is on its way, nil when nothing needs one and false when it cannot be saved.
local asked
local function save(closing)
  if not note_id and #sent == 0 and not editor.value:find("%S") then
    if closing then return end
    message = "Enter a title or note text first"
    return false
  end
  if not dirty() then return end
  if not editor.value:find("%S") then
    message = "Empty note. Ctrl+X twice to discard"
    return false
  end
  if save_note.pending and asked == editor.value then return true end
  if not note_id and not fresh_id then
    local id, err = new_note_id()
    if not id then message = err return false end
    fresh_id = id
  end
  asked = editor.value
  return save_note:run(asked)
end

local function reload_note()
  if not note_id then app.closed = true return end
  editor:set(draft.text)
  sent, unconfirmed_save = {}, nil
  notify("Changes discarded")
  examine_again()
  ui.queries(app.host):invalidate{ "notes" }
end

local delete_note = app:mutation{
  scope = "notes", invalidates = { { "notes" } },
  run = function(exec, item)
    local request, err = rex.json.encode{ id = item.id, original = item.text }
    if not request then return nil, err end
    local done, why, result = store_run(exec, item.origin, "delete", request, "Cannot delete note")
    if done or not unsure(result) then return done, why end
    -- Look instead of sending it again.
    local text = stored_text(exec, item.origin, item.id)
    if text == false then return "" end
    doubts = doubts + 1
    why = text and still_here(item) or ("Couldn't confirm the delete of " .. item.name) + G.sep + why
    item.lost = { item = item, text = why, doubts = doubts, seen = text ~= nil }
    return nil, why
  end,
  on_success = function(_, item)
    drop_delete(item)
    notify("Deleted " .. item.name)
  end,
  on_error = function(err, item)
    drop_delete(item)
    if item.lost then unconfirmed_deletes[#unconfirmed_deletes + 1] = item.lost end
    message = not item.lost and err or nil
  end,
}

local handle = app.handle
function app:handle(action, y, x)
  if action and action ~= "idle" then touched = true end
  return handle(self, action, y, x)
end

function app:on_key(action, y, x)
  if not action or action == "idle" then return false end
  local confirm = discarding and expires and os.time() < expires
  discarding, message, expires = nil, nil, nil
  for i = #unconfirmed_deletes, 1, -1 do
    if unconfirmed_deletes[i].seen then table.remove(unconfirmed_deletes, i) end
  end
  local item = list:current()
  if draft and (action == "save" or action == "quit" or action == "close") then
    local saving = save(action ~= "save")
    if action == "save" then
      if saving == nil then notify("Saved") end
    elseif saving ~= false then
      self.closed = true -- the pane stays until the save ends, and after one that failed
    end
  elseif draft and save_note.pending and (action == "discard" or action == "confirm_discard") then
    notify("Still saving", "warning")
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
    if not group.store then
      local place_kind = group == folder and self.where and self.where.kind
      self:notify(place_kind == "pending" and "Still looking for the work folder. Try again in a moment."
        or place_kind == "unreachable" and "The work pane is gone. Use Home."
        or "Choose a work folder or use Home.", "warning")
      return true
    end
    open_editor(group.origin or group.store)
  elseif item and action == "rename" then
    rename_note(item)
  elseif item and (action == "delete" or action == "delete_note") then
    local title = item.text:match("^[^\r\n]*")
    local name = title:find("%S") and "“" .. ui.fit_head(title, 60) .. "”" or "this untitled note"
    self:confirm("Delete " .. name .. "?", function()
      -- The text and the store that the question showed.
      delete_note:run{ id = item.id, text = item.text, origin = item.origin, name = name }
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
  local known = false
  local function follow()
    local where = app.where
    -- Only the pane that opened Notes can name the folder of a shell that does not report its own.
    if where.kind == "local" and not where.cwd and not known then
      where = { kind = "local", id = "local", cwd = rex.args.directory }
    end
    known = known or where.cwd ~= nil
    app:end_source()
    folder.store = folder_store(where)
    follow_group(folder)
    combine()
    -- Nothing reads the folder that was left, so its delete stays unknown until a key.
    for _, lost in ipairs(unconfirmed_deletes) do
      local origin = lost.item.origin
      if origin.directory and not (folder.store and same_store(folder.store, origin)) then lost.seen = true end
    end
  end
  if rex.args.work_block then
    ui.host.follow(app, { rex = rex, block = rex.args.work_block, on_change = follow, on_cwd = follow })
  else
    app.where = { kind = "local", id = "local", cwd = rex.args.directory }
  end
  follow()
end
follow_group(personal)
if grouped then combine() end -- shows that both sections load; a single list says so until its first rows
app:run { id = is_editor and "note-editor" or "notes-view", app = "rex-notes" }
