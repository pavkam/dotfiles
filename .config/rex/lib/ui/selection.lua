local ui = ...
local terminal = "com.superlogical.terminal"
local agents = { codex = true, claude = true, opencode = true, gemini = true, aider = true,
  copilot = true, crush = true, pi = true, vibe = true }
local shells = { sh = true, bash = true, zsh = true, fish = true, dash = true, nu = true, pwsh = true }
local viewers = { ["rex-files"] = true, ["rex-git-log"] = true, ["rex-commit"] = true, ["rex-tasks"] = true,
  ["rex-activity"] = true, ["rex-browser"] = true, ["rex-notes"] = true, ["rex-ui"] = true }

-- Named blocks keep their Rex label. Default shell blocks show the foreground program's terminal title.
function ui.pane_name(host, block)
  local label = block.label or ""
  if label ~= "" and label ~= "shell" and label ~= "terminal" and not shells[label] then return label end
  if block.creator_name == terminal then
    local report = host.block.call(terminal, "title", { block_id = block.block_id })
    if report and report.title and report.title:find("%S") then return report.title end
  end
  return label
end

-- The opener is the last known work pane, and survives nested viewers. When
-- it disappears, only recognized interactive programs qualify automatically.
local function destination(host, block, origin)
  local id = block.block_id
  if id == host.block_id or block.creator_name ~= terminal then return end
  local label = block.label or ""
  if label:match("^task%-") or label:match("^media%-") then return end
  local status = host.block.call(terminal, "program_status", { block_id = id })
  if not status then return end
  local agent
  for _, report in ipairs(status.records or {}) do
    local name = report.effective_app or report.app
    if viewers[name] or viewers[report.app] then return end
    if agents[name] then agent = name end
  end
  local process = host.block.call(terminal, "process", { block_id = id })
  local fg = process and process.foreground
  if not fg and not agent then return end
  local name = fg and fg.name or ""
  if name == "rex" then return end
  agent = agent or (agents[name] and name)
  if id == origin or agent or shells[name] then
    return { id = id, label = label, program = agent or name, agent = agent }
  end
end

local function targets(host, only)
  local result, err = host.session.list_blocks{}
  if not result then return nil, err end
  local blocks, window = result.blocks or {}, nil
  for _, block in ipairs(blocks) do
    if block.block_id == host.block_id and block.placement == "placed" then window = block.window_id break end
  end
  local origin = host.args.work_block or host.args.source_block
  local items, others, agent, count = {}, {}, nil, 0
  for _, block in ipairs(blocks) do
    if window and block.window_id == window and block.placement == "placed" and (not only or only == block.block_id) then
      if block.block_id == origin then
        local opener = destination(host, block, origin)
        if opener then return { opener }, nil, opener end
      else
        others[#others + 1] = block
      end
    end
  end
  for _, block in ipairs(others) do
    local item = destination(host, block, origin)
    if item then
      items[#items + 1] = item
      if item.agent then agent, count = item, count + 1 end
    end
  end
  return items, nil, (count == 1 and agent) or (#items == 1 and items[1])
end

local function paste(host, id, text)
  if text:find("[%z\1-\8\11\12\14-\31\127]") or text:find("\194[\128-\159]") then
    return nil, "Selection contains terminal control characters"
  end
  if text:find("[\t\r\n]") then
    local modes, err = host.block.call(terminal, "modes", { block_id = id })
    if not modes then return nil, err end
    local bracketed
    for _, mode in ipairs(modes.modes or {}) do
      if mode.number == 2004 then bracketed = mode.set end
    end
    if not bracketed then return nil, "Multiline or tabbed text needs bracketed paste" end
  end
  local sent, err = host.call("block.event", { session_id = host.session_id, block_id = id,
    event = { type = "paste", payload = { text = text } } })
  if not sent then return nil, err end
  local _, focus_err = host.session.focus_block{ block_id = id }
  return true, focus_err
end

function ui.copy_selection(app, focus, send)
  local field = focus and focus.cell_editor and focus.cell_editor.field or focus
  local text = field and field.selected_text and field:selected_text()
  local empty
  if not text then text, empty = app:selected_value() end
  if not text or text == "" then app.edit_notice = empty or "Nothing selected" return end
  text = tostring(text)
  local host = app.host or rex
  local copied, copy_err = ui.copy_text(text, host)
  if not send then
    -- Name what was copied; the footer trims a long value.
    if copied then app:notify("Copied " .. (text:match("^[^\r\n]*") or ""), "success")
    else app:notify(copy_err or "Cannot copy selection", "error") end
    return
  end
  app.edit_notice = copied and "Copied" or copy_err

  local function finish(id)
    local sent, err = paste(host, id, text)
    if sent then
      app.edit_notice = (copied and "Copied and pasted" or "Pasted · clipboard unavailable")
        .. (err and " · " .. err or "")
    else
      app.edit_notice = (copied and "Copied · " or "") .. (err or "Could not paste")
    end
  end
  local items, err, preferred = targets(host)
  if preferred then finish(preferred.id) return end
  if not items or #items == 0 then
    app.edit_notice = (copied and "Copied · " or "") .. (err or "No work pane in this tab")
    return
  end
  local list = ui.list{
    items = items,
    search_text = function(item) return item.label .. " " .. item.program .. " " .. item.id end,
    format = function(item)
      return { label = item.label, detail = item.program .. "  " .. item.id:sub(-6) }
    end,
  }
  function list:on_open(item)
    app:pop()
    local valid, failure = targets(host, item.id)
    if valid and valid[1] then finish(item.id)
    else app.edit_notice = failure or "Work pane no longer available" end
  end
  app:push(ui.app{ body = ui.column{ ui.label{ text = "Paste into work pane", style = "title" }, list },
    focus = list, search = list, shortcuts = { title = "Paste into work pane",
      { "Enter", "Paste into the selected pane and focus it" }, { "Esc", "Cancel" } },
    hints = { { "↵", "Paste", "success" }, ui.move_hint, { "Esc", "Cancel", "muted" } } })
end

local copy_hint = { "⌃C", "Copy", "accent", priority = 3 }
local paste_hint = { "⌃V", "Send", "info", priority = 3 }

-- label names what ⌃C copies when the view has its own Copy (Files: "Copy path").
function ui.selection_hints(hints, width, label)
  local result, primary = {}, nil
  for i, hint in ipairs(hints) do
    result[i] = hint
    if not primary and (hint[1] == "↵" or hint[1] == "F2" or hint[1] == "F4") then primary = i end
  end
  -- Keep the primary action and the destination shortcut visible in narrow panes.
  if width < 50 then
    if primary then table.insert(result, 1, table.remove(result, primary)) end
    primary = primary and 1 or 0
  end
  local after = primary or #result
  table.insert(result, after + 1, label and { "⌃C", label, "accent", priority = 3 } or copy_hint)
  table.insert(result, after + 2, paste_hint)
  return result
end

function ui.selection_shortcuts(source)
  local result = { title = source.title }
  for _, row in ipairs(source) do result[#result + 1] = row end
  result[#result + 1] = { section = "Selection" }
  result[#result + 1] = { "Ctrl+C", "Copy highlighted text or the selected item" }
  result[#result + 1] = { "Ctrl+V", "Copy the selection and paste it into the work pane" }
  return result
end
