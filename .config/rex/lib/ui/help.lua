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
        append(ui.section_line(colw, last, { inset = colw >= 20 and " " or "" }))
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

local function header(app, w)
  local title = ui.text(app.shortcuts.title)
  local left = {}
  if title ~= "" then left = { { title, "focus" }, { "  /  ", "muted" } } end
  left[#left + 1] = { "Keyboard shortcuts", "title" }
  local right = app.guide_field.value == "" and { { "Type", "focus" }, { " to filter", "muted" } } or {}
  if ui.measure(left) + ui.measure(right) + 4 > w then left = { { title ~= "" and title or "Keys", "focus" } } end
  if w < 19 then right = {} end
  if w >= 20 then table.insert(left, 1, " ") end
  local space = math.max(0, w - ui.measure(right) - (w >= 20 and 1 or 0))
  return ui.line(space, left) .. ui.line(w - space, right)
end

function ui.help_frame(app, w, h)
  local field = app.guide_field
  local lines, meta = ui.shortcuts(w, app.guide_shortcuts, field.value)
  local frame = {}
  local searching = field.value ~= "" and h >= 2
  if h >= 2 then frame[1] = header(app, searching and w - ui.search_width(w) or w) end
  if meta.count == 0 then lines[1] = ui.line(w, { { "No matching shortcuts", "warning" } }) end
  local hints = { w >= 48 and ui.guide_hints[1] or { "F1", "Back", "key" } }
  local footer = h >= 3 and 1 or 0
  local divider = h >= 7 and 1 or 0
  local first = h >= 2 and 2 or 1
  local page = h - first + 1 - footer - divider
  if searching then
    hints[1], hints[2] = { "F1", "Back", "key" }, { "⌃U", "Clear", "key" }
  end
  local scroll = #lines > page
  if scroll then
    if #meta.sections > 1 then hints[#hints + 1] = { "Tab", w < 44 and "Jump" or "Section", "key" } end
    if w >= 42 or #hints == 1 then hints[#hints + 1] = ui.guide_hints[2] end
    if w >= 64 then hints[#hints + 1] = { "PgUp/PgDn", "Page", "key" } end
  end
  -- Keep the same shortcut in view when a resize changes word wrapping.
  if app.help_width and app.help_width ~= w and app.help_anchor and app.help_top > 1 then
    for i, n in ipairs(meta.entries) do
      if n == app.help_anchor then
        app.help_top = i
        break
      end
    end
  end
  app.help_count, app.help_page, app.help_sections = #lines, page, meta.sections
  local top = math.min(app.help_top, math.max(1, #lines - page + 1))
  app.help_top, app.help_width, app.help_anchor = top, w, meta.entries[top]
  local last = math.min(#lines, top + page - 1)
  -- Add breathing room only when the entire guide still fits.
  local spaced = meta.spaced ~= false and #lines + #meta.sections <= page
  if not spaced and #lines < page then first = first + 1 end
  local section = 1
  for i = top, last do
    if spaced and i == meta.sections[section] then
      first, section = first + 1, section + 1
    end
    frame[first + i - top] = lines[i]
  end
  if footer > 0 then
    local count = meta.count .. (meta.count == 1 and " shortcut" or " shortcuts")
    if scroll then
      local a, b = meta.entries[top], meta.entries[last]
      count = (a == b and tostring(a) or a .. "–" .. b) .. "/" .. meta.count
    end
    if w < ui.width(count) + 10 then count = "" end
    local foot = ui.footer(w, { hints = hints, count_width = ui.width(count) })
    ui.place_footer(frame, h, w, foot, count, divider == 1)
  end
  if searching then return frame, ui.draw_search(app, field, frame, w) end
  return frame
end

function ui.help_key(app, key, y, x)
  if not key or key == "idle" then return false end
  if key == "quit" or key == "help" then
    app.help_top, app.guide_field, app.guide_shortcuts, app.help_anchor = nil, nil, nil, nil
  elseif key == "tab" or key == "backtab" then
    local stops = { 1 }
    for _, start in ipairs(app.help_sections or {}) do
      local pos = math.min(start, app.help_count - app.help_page + 1)
      if pos > stops[#stops] then stops[#stops + 1] = pos end
    end
    local dest = key == "tab" and 1 or stops[#stops]
    for _, pos in ipairs(stops) do
      if key == "tab" and pos > app.help_top then
        dest = pos
        break
      end
      if key == "backtab" and pos < app.help_top then dest = pos end
    end
    app.help_top = dest
  else
    app.help_top = ui.navigate(app.help_top, app.help_count or 1, key, app.help_page) or app.help_top
  end
  return true
end
