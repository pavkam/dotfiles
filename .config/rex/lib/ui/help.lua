local ui = ...

local function binding(row)
  local spans = { { row[1], row.style or "focus" } }
  if row.alias then
    spans[2] = { " · ", "muted" }
    spans[3] = { row.alias, "accent" }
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
        ui.text(item[1]),
        ui.text(item[2]),
        alias = item.alias and ui.text(item.alias),
        style = item.style,
        section = section,
      }
      local words = table.concat({ row[1], row.alias or "", row[2], section or "" }, " ")
      if words:lower():find(needle, 1, true) then
        row.keys = binding(row)
        widest = math.max(widest, ui.measure(row.keys))
        matches[#matches + 1] = row
      end
    end
  end

  local lines, meta = {}, { sections = {}, entries = {}, count = #matches }
  local inset = w >= 50 and 3 or w >= 20 and 1 or 0
  local room = math.max(1, w - inset)
  local key_width = math.min(widest, w < 48 and 10 or math.floor(room * 0.42))
  local gap = w >= 50 and 3 or 2
  local last_section
  for number, row in ipairs(matches) do
    local function append(text)
      lines[#lines + 1] = text
      meta.entries[#lines] = number
    end
    if row.section ~= last_section then
      last_section = row.section
      meta.sections[#meta.sections + 1] = #lines + 1
      local label = (w >= 20 and " " or "") .. last_section .. "  "
      append(
        ui.line(
          w,
          { { label, "help_section" }, { string.rep("─", math.max(0, w - ui.width(label) - 1)), "divider" } }
        )
      )
    end
    local indent = string.rep(" ", inset)
    if ui.measure(row.keys) <= key_width and room - key_width - gap >= 13 then
      local details = ui.wrap_words(row[2], room - key_width - gap)
      append(indent .. ui.line(key_width, row.keys) .. string.rep(" ", gap) .. details[1])
      for i = 2, #details do
        append(string.rep(" ", inset + key_width + gap) .. details[i])
      end
    else
      local key = row[1] .. (row.alias and " · " .. row.alias or "")
      if ui.width(key) <= room then
        append(indent .. ui.line(room, row.keys))
      else
        for _, part in ipairs(ui.wrap_words(key, room)) do
          append(indent .. ui.line(room, { { part, row.style or "focus" } }))
        end
      end
      local offset = w >= 8 and inset + 2 or 0
      for _, part in ipairs(ui.wrap_words(row[2], math.max(1, w - offset))) do
        append(string.rep(" ", offset) .. part)
      end
    end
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
  local hints = { w >= 48 and ui.guide_hints[1] or { "F1", "Back", "special" } }
  local footer = h >= 3 and 1 or 0
  local divider = h >= 7 and 1 or 0
  local first = h >= 2 and 2 or 1
  local page = h - first + 1 - footer - divider
  if searching then
    hints[1], hints[2] = { "F1", "Back", "special" }, { "⌃U", "Clear", "accent" }
  end
  local scroll = #lines > page
  if scroll then
    if #meta.sections > 1 then hints[#hints + 1] = { "Tab", w < 44 and "Jump" or "Section", "warning" } end
    if w >= 42 or #hints == 1 then hints[#hints + 1] = ui.guide_hints[2] end
    if w >= 64 then hints[#hints + 1] = { "PgUp/PgDn", "Page", "accent" } end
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
  local spaced = #lines + #meta.sections <= page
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
