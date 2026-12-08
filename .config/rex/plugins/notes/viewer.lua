local ui = ui or dofile(rex.args.ui_path)
local terminal = "com.superlogical.terminal"
local source = assert(rex.args.source_block)
local session = assert(rex.session_id)
local path, store = assert(rex.args.path), assert(rex.args.store)
local keys = {
  ["\3"] = "copy", ["[99;5u"] = "copy",
  ["\16"] = "paste", ["[112;5u"] = "paste",
  j = "down", ["[B"] = "down", ["OB"] = "down",
  k = "up", ["[A"] = "up", ["OA"] = "up",
  ["[5~"] = "page_up", ["[6~"] = "page_down",
  g = "first", ["[H"] = "first", ["OH"] = "first", ["[1~"] = "first",
  G = "last", ["[F"] = "last", ["OF"] = "last", ["[4~"] = "last",
  ["\r"] = "open", ["\n"] = "open", ["[13u"] = "open",
  ["\127"] = "back", ["\8"] = "back", ["[127u"] = "back",
  ["[3~"] = "delete", ["[57349u"] = "delete",
  ["?"] = "help", ["OP"] = "help", ["[P"] = "help", ["[11~"] = "help", ["[57364u"] = "help",
}
local read_input = ui.input(keys, {})
local copy_hint = { "⌃C", "Copy", 36 }
local paste_hint = { "⌃P", "Paste", 34 }
local delete_hint = { "Del", "Delete", 31 }
local hints = { ui.keys_hint, ui.move_hint, { "↵", "Open", 32 }, copy_hint, paste_hint, delete_hint, ui.close_hint }
local detail_hints = {
  ui.keys_hint, { "⌫", "Back", 35 }, { "↑↓", "Scroll", 36 }, copy_hint, paste_hint, delete_hint, ui.close_hint,
}
local shortcuts = {
  { "Ctrl+Space then Enter", "Save the terminal selection or clipboard text" },
  { "Ctrl+Space then n", "Toggle Notes in the current tab" },
  { "↑ / ↓ · j / k", "Move or scroll through the expanded note" },
  { "PgUp / PgDn · g / G", "Move a page or jump to the first or last row" },
  { "Click / Enter", "Expand the selected note" },
  { "Backspace", "Return from the expanded note" },
  { "Ctrl+C", "Copy the whole note to the Mac clipboard" },
  { "Ctrl+P", "Paste the whole note into the terminal that opened Notes" },
  { "Delete", "Delete the selected note" },
  { "Esc", "Close Notes" },
  { "F1 / ?", "Toggle this shortcut guide" },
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

local function run()
  local notes, raw, drawn = {}, nil, {}
  local rows, columns = 24, 80
  local selected, top, visible = 1, 1, 1
  local detail, detail_top, help_top, line_count
  local message, expires, read_error
  local checked, dirty = nil, true

  local function notify(text)
    message, expires = text, os.time() + 4
  end

  local function refresh()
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
    local id = notes[selected] and notes[selected].id
    local restored
    for index, item in ipairs(data) do
      if item.id == id then restored = index; break end
    end
    if detail and not restored then detail, detail_top = nil, nil end
    selected = restored or math.max(1, math.min(selected, #data))
    notes, raw = data, contents
  end

  local function draw()
    local frame = {}
    local item = notes[selected]
    local lines
    local first_row = 1
    if help_top then
      frame[1] = ui.paint("1", ui.fit_head("Keyboard shortcuts", columns))
      first_row = 2
      lines = ui.shortcuts(columns, shortcuts)
    elseif detail and item then
      lines = ui.wrap_text(item.text:gsub("\r\n", "\n"), columns)
    end

    line_count = lines and #lines or #notes
    local count = (line_count == 0 and "0" or tostring(help_top or detail_top or selected)) .. "/" .. line_count
    local footer = rows > 1 and ui.footer(columns, {
      hints = help_top and ui.guide_hints or detail and detail_hints or hints,
      count_width = 2 * #tostring(line_count) + 1,
      message = not help_top and (message or read_error),
      wrap = rows >= 5,
    }) or {}
    local divider = #footer > 0 and rows >= #footer + first_row + 1
    visible = math.max(0, rows - first_row + 1 - #footer - (divider and 1 or 0))

    if lines then
      local first = math.max(1, math.min(help_top or detail_top, #lines - math.max(1, visible) + 1))
      if help_top then help_top = first else detail_top = first end
      for i = first, math.min(#lines, first + visible - 1) do frame[i - first + first_row] = lines[i] end
      count = first .. "/" .. #lines
    else
      if selected < top then top = selected end
      if selected >= top + visible then top = selected - math.max(1, visible) + 1 end
      top = math.max(1, math.min(top, #notes - math.max(1, visible) + 1))
      if #notes == 0 and visible > 0 then
        frame[1] = ui.paint("90", ui.fit_head("Ctrl+Space, Enter to save text", columns))
      end
      for i = top, math.min(#notes, top + visible - 1) do
        local preview = ui.display(notes[i].text:match("[^\r\n]+") or "")
        local text = ui.fit_head("  " .. preview, columns)
        if i == selected then
          text = ui.paint(ui.selection.marker, "❯", ui.selection.background)
            .. ui.paint(ui.selection.text, ui.fit_head(" " .. preview, columns - 1, true))
        end
        frame[i - top + 1] = text
      end
    end
    ui.place_footer(frame, rows, columns, footer, count, divider)
    ui.render(frame, drawn, rows)
  end

  local function move(action, index, limit)
    local page = math.max(1, visible)
    local offsets = { up = -1, down = 1, page_up = -page, page_down = page, wheel_up = -3, wheel_down = 3 }
    if action == "first" then return 1 end
    if action == "last" then return math.max(1, limit) end
    return math.max(1, math.min(index + (offsets[action] or 0), limit))
  end

  while true do
    local now = os.time()
    if expires and now >= expires then message, expires, dirty = nil, nil, true end
    if now ~= checked then
      checked = now
      local previous_raw, previous_error = raw, read_error
      read_error = nil
      refresh()
      dirty = dirty or raw ~= previous_raw or read_error ~= previous_error
      local size = rex.block.call(terminal, "size")
      if size and size.rows > 0 and size.columns > 0 and (size.rows ~= rows or size.columns ~= columns) then
        rows, columns, drawn = size.rows, size.columns, {}
        dirty = true
      end
    end
    if dirty then draw(); dirty = false end
    local action, row = read_input()
    if action == "quit" then return end
    if action then
      dirty = true
      message, expires = nil, nil
      local item = notes[selected]
      if action == "help" then
        help_top = not help_top and 1 or nil
      elseif help_top then
        help_top = move(action, help_top, line_count)
      elseif item and action == "copy" then
        local result, err = rex.exec({ "/usr/bin/pbcopy" }, { stdin = item.text, timeout = 3 })
        if result and result.ok then
          notify("Copied")
        else
          message = err or "Cannot copy the note"
        end
      elseif item and action == "paste" then
        local sent, err = paste(item.text)
        if sent and not err then notify("Pasted") else message = err end
      elseif item and action == "delete" then
        local result, err = rex.exec({ "python3", store, path, "delete" }, { stdin = item.id, timeout = 5 })
        if result and result.ok then
          detail, detail_top = nil, nil
          refresh()
          message = "Deleted"
        else
          message = err or result.stderr
        end
      elseif detail then
        if action == "back" then
          detail, detail_top = nil, nil
        else
          detail_top = move(action, detail_top, line_count)
        end
      elseif item and action == "open" then
        detail, detail_top = true, 1
      elseif action == "click" and row >= 1 and row <= visible and notes[top + row - 1] then
        selected, detail, detail_top = top + row - 1, true, 1
      else
        selected = move(action, selected, #notes)
      end
    end
  end
end

ui.full_screen({ id = "notes-view", app = "rex-notes" }, { kitty_keys = true }, run)
