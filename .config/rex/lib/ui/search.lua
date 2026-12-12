local ui = ...

-- Views own their query. Refreshes and page changes can replace it independently
-- of the editor, so sync only when the model really changed.
function ui.search_field(view, opts)
  local query = ui.resolve(view.query, view) or ""
  if not view.search_field then
    local field = ui.field(opts or {})
    function field:on_change(value)
      view:filter(value)
      if self.select_first then view:select(1) end
    end
    view.search_field = field
  end
  local field = view.search_field
  if field.value ~= query then field:set(query) end
  return field
end

local edit = {
  backspace = true, delete = true, clear = true, undo = true, select_all = true,
  left = true, right = true, word_left = true, word_right = true,
  document_start = true, document_end = true,
}

function ui.search_input(field, key, value, x)
  if not field or not key then return false end
  if key ~= "text" and key ~= "insert" then
    if field.value == "" then return false end
    if key == "quit" then key = "clear" end
    if not edit[key] and not key:match("^select_") then return false end
  end
  field:handle(key, value, x)
  return true
end

function ui.search_hints(hints, searching, empty)
  if searching and empty then
    return { { "Esc", "Clear filter", "special" } }
  end
  local result = { searching and { "⌃U", "Clear", "special" } or { "Type", "to filter", "accent" } }
  for _, hint in ipairs(hints) do
    local key = hint[1]
    if key ~= "F1" and not (searching and (key == ui.close_hint[1] or key == "Esc" or key == "⌫")) then
      result[#result + 1] = hint
    end
  end
  return result
end

-- Keep the left edge stable as the query grows. The field scrolls internally.
function ui.search_width(w)
  return math.min(w, 26, math.max(8, math.min(18, math.floor(w / 2)), math.floor(w / 3)))
end

function ui.draw_search(app, field, frame, w)
  local width = ui.search_width(w)
  local left = w - width
  local icon = app.icons == false and "⌕" or ""
  field.prefix = width >= 18 and "  " .. icon .. "  " or width >= 8 and " " .. icon .. " " or ""
  local lines, _, col = field:draw(width, 1, true)
  frame[1] = (frame[1] or string.rep(" ", left)) .. lines[1]
  app.search_x = left + 1
  return col and 1, col and left + col
end

function ui.search_shortcuts(source)
  local shortcuts = { title = source.title }
  for _, row in ipairs(source) do shortcuts[#shortcuts + 1] = row end
  shortcuts[#shortcuts + 1] = { section = "Search" }
  shortcuts[#shortcuts + 1] = { "Type", "Filter the current view" }
  shortcuts[#shortcuts + 1] = { "↑ ↓", "Move through matches" }
  shortcuts[#shortcuts + 1] = { "← →", "Move the cursor in the filter" }
  shortcuts[#shortcuts + 1] = { "Backspace", "Remove a character" }
  shortcuts[#shortcuts + 1] = { "Ctrl+A", "Select the full filter" }
  shortcuts[#shortcuts + 1] = { "Esc", "Clear the filter", alias = "Ctrl+U" }
  return shortcuts
end
