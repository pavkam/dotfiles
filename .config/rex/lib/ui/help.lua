local ui = ...

local function binding(row)
  local spans = { { row[1], row.style or "key" } }
  if row.alias then
    spans[2] = { " · ", "muted" }
    spans[3] = { row.alias, row.style or "key" }
  end
  return spans
end

-- Plain {key, description} pairs work alongside optional section markers.
function ui.shortcuts(w, shortcuts, query)
  local matches, section, widest = {}, nil, 0
  local needle = (query or ""):lower()
  for _, item in ipairs(shortcuts) do
    if item.section then
      section = ui.text(item.section)
    else
      local row = {
        ui.key_label(item[1]),
        ui.text(item[2]),
        alias = item.alias and ui.key_label(item.alias),
        style = item.style,
        section = section,
      }
      -- Match both the written key ("Ctrl+U") and its displayed form ("⌃U").
      local words = table.concat({ ui.text(item[1]), row[1], ui.text(item.alias or ""), row.alias or "", row[2],
        section or "" }, " ")
      if words:lower():find(needle, 1, true) then
        row.keys = binding(row)
        widest = math.max(widest, ui.measure(row.keys))
        matches[#matches + 1] = row
      end
    end
  end

  local meta = { sections = {}, entries = {}, count = #matches }
  local function pad(text, n)
    local used = ui.width((text:gsub("\27%[[%d;]*m", "")))
    return used < n and text .. string.rep(" ", n - used) or text
  end
  -- Lay out whole sections in one column colw cells wide. Keys longer than the key
  -- column (at most 16 cells) wrap inside it, beside the first line of their description.
  -- Break keys only at " / ", " · " or after "+", so "Shift+Home/End" never splits inside a word.
  -- Returns nil when one piece is wider than the column; the caller then stacks key and description.
  local function wrap_key(key, cells)
    local pieces, lines, line = {}, {}, ""
    local rest = key
    while rest ~= "" do
      local s, e = rest:find(" / ", 1, true)
      local s2, e2 = rest:find(" · ", 1, true)
      local s3, e3 = rest:find("+", 1, true)
      local best_e
      for _, pair in ipairs({ { s, e }, { s2, e2 }, { s3, e3 } }) do
        if pair[1] and (not best_e or pair[2] < best_e) then best_e = pair[2] end
      end
      if not best_e or best_e >= #rest then pieces[#pieces + 1] = rest break end
      pieces[#pieces + 1], rest = rest:sub(1, best_e), rest:sub(best_e + 1)
    end
    for _, piece in ipairs(pieces) do
      if ui.width((piece:gsub("%s+$", ""))) > cells then return nil end
      local joined = (line .. piece):gsub("%s+$", "")
      if line ~= "" and ui.width(joined) > cells then
        lines[#lines + 1] = (line:gsub("%s+$", ""))
        line = piece
      else
        line = line .. piece
      end
    end
    if line ~= "" then lines[#lines + 1] = (line:gsub("%s+$", "")) end
    return lines
  end
  -- spaced: a blank row between sections inside the column (two-column layout).
  local function column(rows, colw, spaced)
    local out, entries, starts = {}, {}, {}
    local inset = colw >= 50 and 3 or colw >= 20 and 1 or 0
    local room = math.max(1, colw - inset)
    local key_width = math.max(1, math.min(widest, colw < 48 and 10 or 16, math.floor(room * 0.42)))
    local gap = colw >= 50 and 3 or 2
    local desc = room - key_width - gap
    local indent = string.rep(" ", inset)
    local last
    for _, row in ipairs(rows) do
      local function append(text)
        out[#out + 1] = pad(text, colw)
        entries[#out] = row.number
      end
      if row.section ~= last then
        if spaced and last then out[#out + 1] = string.rep(" ", colw) end
        last = row.section
        starts[#starts + 1] = #out + 1
        entries[#out + 1] = row.number
        ui.append_section(out, ui.section_line(colw, last, { inset = colw >= 20 and " " or "" }), string.rep(" ", colw))
      end
      local key = row[1] .. (row.alias and " · " .. row.alias or "")
      local keys
      if colw < 48 then key = key:gsub("Double%-click", "2×click") end
      if desc >= 13 then
        keys = { row.keys }
        if ui.measure(row.keys) > key_width or key ~= row[1] .. (row.alias and " · " .. row.alias or "") then
          local parts = wrap_key(key, key_width)
          keys = parts and {} or nil
          for _, part in ipairs(parts or {}) do keys[#keys + 1] = { { part, row.style or "key" } } end
        end
      end
      if keys then
        local details = ui.wrap_words(row[2], desc)
        for i = 1, math.max(#keys, #details) do
          local cell = keys[i] and ui.line(key_width, keys[i]) or string.rep(" ", key_width)
          append(indent .. cell .. string.rep(" ", gap) .. (details[i] or ""))
        end
      else
        if ui.width(key) <= room then
          append(indent .. ui.line(room, row.keys))
        else
          for _, part in ipairs(ui.wrap_words(key, room)) do
            append(indent .. ui.line(room, { { part, row.style or "key" } }))
          end
        end
        local offset = colw >= 8 and inset + 2 or 0
        for _, part in ipairs(ui.wrap_words(row[2], math.max(1, colw - offset))) do
          append(string.rep(" ", offset) .. part)
        end
      end
    end
    return out, entries, starts
  end

  local groups = {}
  for number, row in ipairs(matches) do
    row.number = number
    if not groups[#groups] or groups[#groups].section ~= row.section then
      groups[#groups + 1] = { section = row.section, rows = {} }
    end
    table.insert(groups[#groups].rows, row)
  end
  local lines = {}
  if w >= 120 and #groups >= 2 then
    -- Wide panes: two balanced columns of whole sections with a 4-cell gutter, centred.
    local colw = math.min(76, math.floor((w - 4) / 2))
    local heights, total = {}, 0
    for i, group in ipairs(groups) do
      heights[i] = #column(group.rows, colw) + 1
      total = total + heights[i]
    end
    local split, best, sum = 1, math.huge, 0
    for k = 1, #groups - 1 do
      sum = sum + heights[k]
      local tallest = math.max(sum, total - sum)
      if tallest < best then split, best = k, tallest end
    end
    local left_rows, right_rows = {}, {}
    for i, group in ipairs(groups) do
      for _, row in ipairs(group.rows) do table.insert(i <= split and left_rows or right_rows, row) end
    end
    local left, left_entries, left_starts = column(left_rows, colw, true)
    local right, right_entries, right_starts = column(right_rows, colw, true)
    -- The columns carry their own section spacing.
    meta.spaced = false
    local margin = string.rep(" ", math.floor((w - colw * 2 - 4) / 2))
    local blank = string.rep(" ", colw)
    for i = 1, math.max(#left, #right) do
      lines[i] = pad(margin .. (left[i] or blank) .. "    " .. (right[i] or blank), w)
      meta.entries[i] = left_entries[i] or right_entries[i]
    end
    local seen = {}
    for _, list in ipairs({ left_starts, right_starts }) do
      for _, start in ipairs(list) do
        if not seen[start] then seen[start] = true meta.sections[#meta.sections + 1] = start end
      end
    end
    table.sort(meta.sections)
  else
    -- One section on a wide pane stays readable at 96 columns, centred.
    local colw = w >= 120 and 96 or w
    local margin = string.rep(" ", math.floor((w - colw) / 2))
    local out, entries, starts = column(matches, colw)
    for i, line in ipairs(out) do lines[i] = margin ~= "" and pad(margin .. line, w) or line end
    meta.entries, meta.sections = entries, starts
  end
  return lines, meta
end

-- Keep contextual meanings (e.g. arrows in a filter) distinct from the
-- same keys outside it. Shared gestures use the same groups in every view.
local groups = { Navigation = "Navigate", Keys = "Navigate", ["Text selection"] = "Selection",
  ["Source search"] = "Search", Pane = "Panes", Filter = "Search", Shortcuts = "Current view" }
local function shortcut_group(section, key, text)
  if section == "Search" or section == "Selection" or section == "Editing" then return section end
  if key == "Marks" or key:match("Shift%+Click") then return "Selection" end
  if key == "Tab" or key == "Shift+Tab" or key == "Tab / Shift+Tab" then return "Tabs" end
  if key == "/" or key == "Type" then return "Search" end
  if key == "Ctrl+P" or key == "Alt+Space" then return "Rex" end
  if key:match("^Ctrl%+Space →") then return "Panes" end
  if key == "Esc" and text:match("^Close") then return "Panes" end
  if key:match("PgUp") or key:match("PageUp") or key == "Home End" or key:match("Ctrl%+Home") or key == "Wheel"
    or key == "← →" or key == "↑ ↓" then return "Navigate" end
  if text:match("^Copy ") or text:match("^Select text") or text:match("^Select the whole") then return "Selection" end
  return section
end

-- Merge the shortcut reference into Actions. A reference can describe a
-- gesture or several keys, so never infer an executable command from its text.
function ui.palette_shortcuts(app, items, add)
  local field, view = app:search_box()
  local rows = app.source and {} or app.shortcuts or {}
  if field and not app.source then rows = ui.search_shortcuts(rows, app.filter_select_all) end
  if app.source or (view and view.source_search) or app.source_search then
    rows = ui.source_shortcuts(rows, app.source)
  end
  if app.selection_value or app.source then rows = ui.selection_shortcuts(rows, app.send_with_ctrl_p) end
  local by_key = {}
  for _, item in ipairs(items) do
    if item.key then by_key[ui.key_label(item.key)] = item end
  end
  local section = "Current view"
  local function describe(key, description, alias, action, short)
    local label, text = ui.key_label(key), ui.text(description)
    local topic = shortcut_group(section, key, text)
    local command = by_key[label]
    -- A filter can temporarily repurpose a binding from the underlying view.
    if topic == "Search" and command and command.action ~= "search_source" and key ~= "Ctrl+R" then command = nil end
    if command and not command.description then
      command.description, command.alias, command.topic = text, alias, topic
      if command.section == "Current view" then command.section = topic end
      if key:match("^Ctrl%+") or key == "Enter" then command.key = key end
    elseif action then
      add { key = key, label = short or text, description = short and text, action = action, alias = alias, section = topic }
    else
      add { key = key, label = short or text, description = short and text, alias = alias, section = topic, topic = topic,
        reference = true, id = "shortcut:" .. label .. ":" .. text }
    end
  end
  -- Include the letter shortcuts from the same visible tab strips that
  -- handle Alt keys, even when a narrow strip only draws the icons.
  for _, box in ipairs(app.boxes or {}) do
    local tabs = box.node
    if tabs.option_hints and not tabs.disabled then
      for _, tab in ipairs(tabs.items) do
        local name, _, letter = ui.caption(ui.item_label(tab))
        if letter then
          local key = "Alt+" .. letter:upper()
          if not by_key[ui.key_label(key)] then
            add { key = key, label = name, section = "Tabs", id = "tab:" .. key,
              run = function(owner) owner:handle("accelerator", letter) end }
          end
        end
      end
    end
  end
  if field and app.shortcuts and not app.source and not (view and view.source_search) and not app.source_search then
    describe("/", "Search this view")
  end
  for _, entry in ipairs(rows) do
    if entry.section then section = groups[entry.section] or ui.text(entry.section)
    else describe(entry[1], entry[2], entry.alias, entry.action, entry.short) end
  end
  section = "Rex"
  if app.send_with_ctrl_p then describe("F1", "Actions", "F10")
  else describe("Ctrl+P", "Actions", "F1 / F10") end
  if not app.is_page then
    describe("Alt+Space", "Rex commands")
    describe("Ctrl+Space → Ctrl+V", "Split below")
    describe("Ctrl+Space → Ctrl+H", "Split right")
    if view then describe("PageUp / PageDown", "Change page") end
  end
end
