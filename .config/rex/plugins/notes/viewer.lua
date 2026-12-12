local ui = ui or dofile(rex.args.ui_path)
local terminal = "com.superlogical.terminal"
local source = assert(rex.args.source_block)
local session = assert(rex.session_id)
local path, store = assert(rex.args.path), assert(rex.args.store)
local keys = {
  ["\3"] = "copy",
  ["[99;5u"] = "copy",
  ["\16"] = "paste",
  ["[112;5u"] = "paste",
  ["[57349u"] = "delete",
  ["\17"] = "close",
  ["[113;5u"] = "close",
}
local list_keys = setmetatable({
  ["?"] = "help",
  j = "down",
  k = "up",
  g = "first",
  G = "last",
}, { __index = keys })
local edit_keys = setmetatable({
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
local copy_hint = { "⌃C", "Copy", "accent" }
local paste_hint = { "⌃P", "Paste", "info" }
local delete_hint = { "Del", "Delete", "danger" }
local hints =
  { ui.keys_hint, ui.move_hint, { "↵", "Edit", "success" }, copy_hint, paste_hint, delete_hint, ui.close_hint }
local edit_hints = {
  ui.keys_hint,
  { "↓", "Body", "accent" },
  { "⌃S", "Save", "success" },
  { "Esc", "Save & back", "accent" },
  { "⌃Z", "Undo", "special" },
  copy_hint,
  paste_hint,
}
local shortcuts = {
  title = "Notes",
  { section = "Add a note" },
  { "Ctrl+Space → Enter", "Capture selected text, then choose a title" },
  { "Alt+Space", "Search “Add Note” to type a note or save clipboard text" },
  { section = "Notes" },
  { "Enter", "Edit the selected note", alias = "Click" },
  { "Ctrl+C", "Copy selected text or the note body" },
  { "Ctrl+P", "Paste the body into the source terminal" },
  { "Delete", "Delete the selected note", style = "danger" },
  { section = "Editing" },
  { "↓", "Move from the title to the body, even when empty" },
  { "↑", "Return to the title from the first body row" },
  { "Click", "Place the cursor in the title or body" },
  { "Enter", "Insert a line break in the body" },
  { "Ctrl+S", "Save and keep editing" },
  { "Esc", "Save and return to the list" },
  { "Ctrl+X twice", "Discard edits when nothing is selected", style = "danger" },
  { "⌘V", "Insert clipboard text or replace the selection" },
  { "Ctrl+Q", "Save and close Notes" },
  { section = "Navigation" },
  { "↑ ↓", "Move between notes or lines" },
  { "PgUp PgDn", "Move one page" },
  { "Home End", "Go to the start or end of the list or line" },
  { "k j · g G", "Move up, down, first or last in the list" },
  { "Wheel", "Move three rows" },
  { section = "Pane" },
  { "Ctrl+Space → n", "Toggle Notes in this tab" },
  { "F1", "Show or hide shortcuts. In the list, ? also works" },
  { "Esc", "Close Notes from the list", alias = "Ctrl+Q" },
}

local function read_notes()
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

local function paste(text)
  if text:find("[%z\1-\8\11\12\14-\31\127]") or text:find("\194[\128-\159]") then
    return nil, "This note contains terminal control characters. Use Ctrl+C to copy it."
  end
  local state, err = rex.session.list_blocks{}
  if not state then return nil, err end
  local note_tab, source_tab
  for _, block in ipairs(state.blocks or {}) do
    if block.placement == "placed" then
      if block.block_id == rex.block_id then note_tab = block.window_id end
      if block.block_id == source then source_tab = block.window_id end
    end
  end
  if not source_tab or source_tab ~= note_tab then return nil, "The original terminal is no longer beside Notes" end

  local modes, mode_err = rex.block.call(terminal, "modes", { block_id = source })
  if not modes then return nil, mode_err end
  local bracketed
  for _, mode in ipairs(modes.modes or {}) do
    if mode.number == 2004 then bracketed = mode.set end
  end
  if not bracketed and text:find("[\r\n\t]") then
    return nil, "This terminal needs bracketed paste for multiline or tabbed notes. Use Ctrl+C to copy."
  end
  local sent, send_err = rex.call("block.event", {
    session_id = session,
    block_id = source,
    event = { type = "paste", payload = { text = text } },
  })
  if not sent then return nil, send_err end
  local _, focus_err = rex.session.focus_block{ block_id = source }
  return true, focus_err
end

local raw, message, expires, read_error
local editor = ui.document { title_hint = "Unnamed", placeholder = "Write a note…" }
local draft, discarding
local function dirty() return draft and draft.text ~= editor.value end
local function body_of(item)
  local _, body = ui.split_document(item.text)
  return body
end
local list = ui.list {
  empty = "Alt+Space → Add Note",
  format = function(item)
    local title = item.text:match("^[^\r\n]*")
    return title:find("%S") and title or "Unnamed"
  end,
  preview = body_of,
  preview_lines = 2,
  wheel_select = true,
  open_on_click = true,
}
local app = ui.app {
  body = list,
  keys = list_keys,
  shortcuts = ui.edit_shortcuts(shortcuts),
  bracketed_paste = true,
  counter = function(self)
    if not draft then return list:counter() end
    return (dirty() and "● " or "") .. editor:counter(self.width)
  end,
  hints = function()
    if not draft then return hints end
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

local function back()
  draft, discarding = nil, nil
  editor:set("")
  app.body, app.focus, app.keys = list, list, list_keys
end

function list:on_open(item)
  draft = item
  editor:set(item.text)
  app.body, app.focus, app.keys = editor, editor, edit_keys
end

local function refresh()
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
  for _, item in ipairs(data) do
    if type(item) ~= "table" or type(item.id) ~= "string" or type(item.text) ~= "string" then
      read_error = "Invalid entry in Notes JSON"
      return
    end
  end
  list:set_items(data)
  raw = contents
  if draft then
    local item = list:current()
    if not item or item.id ~= draft.id then
      if dirty() then
        message = "Deleted elsewhere. Ctrl+C copies body"
      else
        back()
      end
    elseif item.text ~= draft.text then
      if dirty() then
        message = "Changed elsewhere. Ctrl+C copies body"
      else
        list:on_open(item)
      end
    end
  end
end

function app:on_tick(now)
  local old, err, notice = raw, read_error, message
  if expires and now >= expires then
    message, expires = nil, nil
  end
  refresh()
  return raw ~= old or read_error ~= err or notice ~= message
end

local function notify(text)
  message, expires = text, os.time() + 4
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
  local result, failure = rex.exec({ "python3", store, path, "edit" }, { stdin = payload, timeout = 5 })
  if not result or not result.ok then
    message = failure or (result.stderr or "Cannot save note"):gsub("%s+$", "")
    return false
  end
  draft = { id = draft.id, text = editor.value }
  refresh()
  return true
end

function app:on_key(action)
  if not action or action == "idle" then return false end
  local confirm = discarding and expires and os.time() < expires
  discarding, message, expires = nil, nil, nil
  local item = list:current()
  local text
  if action == "copy" or action == "paste" then
    text = draft and editor.body.value or (item and body_of(item))
    if text == "" then
      notify("Note body is empty")
      return true
    end
  end
  if draft and (action == "save" or action == "quit" or action == "close") then
    local changed = dirty()
    if save() then
      if changed or action == "save" then notify("Saved") end
      if action == "quit" then back() end
      if action == "close" then self.closed = true end
    end
  elseif draft and action == "discard" then
    if not dirty() or confirm then
      back()
      refresh()
    else
      discarding = true
      notify("Ctrl+X again to discard changes")
    end
  elseif draft and action == "tab" then
    editor:handle("tab")
  elseif text and action == "copy" then
    local result, err = rex.exec({ "/usr/bin/pbcopy" }, { stdin = text, timeout = 3 })
    if result and result.ok then
      notify("Copied")
    else
      message = err or "Cannot copy the note"
    end
  elseif text and action == "paste" then
    local sent, err = paste(text)
    if sent and not err then
      notify("Pasted")
    else
      message = err
    end
  elseif not draft and item and action == "delete" then
    local result, err = rex.exec({ "python3", store, path, "delete" }, { stdin = item.id, timeout = 5 })
    if result and result.ok then
      refresh()
      notify("Deleted")
    else
      message = err or result.stderr
    end
  else
    return false
  end
  return true
end

app:run { id = "notes-view", app = "rex-notes" }
