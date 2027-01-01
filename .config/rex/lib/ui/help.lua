local ui = ...
local G = ui.glyphs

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
  if key:find("Ctrl+Space " .. G.arrow_right, 1, true) == 1 then return "Panes" end
  if key == "Esc" and text:match("^Close") then return "Panes" end
  if key:match("PgUp") or key:match("PageUp") or key == "Home End" or key:match("Ctrl%+Home") or key == "Wheel"
    or key == G.arrow_left .. " " .. G.arrow_right or key == G.arrow_up .. " " .. G.arrow_down then return "Navigate" end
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
    describe("Ctrl+Space" + G.arrow_right + "Ctrl+V", "Split below")
    describe("Ctrl+Space" + G.arrow_right + "Ctrl+H", "Split right")
    if view then describe("PageUp / PageDown", "Change page") end
  end
end
