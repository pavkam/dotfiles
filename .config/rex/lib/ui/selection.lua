local ui = ...
local terminal = "com.superlogical.terminal"
local agents = { codex = true, claude = true, opencode = true, gemini = true, aider = true,
  copilot = true, crush = true, pi = true, vibe = true }
local shells = { sh = true, bash = true, zsh = true, fish = true, dash = true, nu = true, pwsh = true }
local aliases = { ["claude-code"] = "claude", ["claude code"] = "claude", ["codex-cli"] = "codex",
  ["gemini-cli"] = "gemini", ["github-copilot"] = "copilot", ["copilot-cli"] = "copilot",
  ["mistral-vibe"] = "vibe", ["opencode-cli"] = "opencode", terminal = "shell" }

-- Names belong to the user. Keep the program type separate so a custom
-- pane label, wrapper process or remote task author keeps its real icon.
function ui.program_kind(name)
  if type(name) ~= "string" then return end
  local program = name:lower():gsub("^.*/", ""):gsub("^%-", ""):gsub(" %(board%)$", "")
  program = aliases[program] or program
  if shells[program] or program == "shell" then return "shell" end
  if agents[program] then return program end
end

function ui.identity_glyph(program, icons)
  local set = icons == false and "unicode" or nil
  return ui.glyph(ui.program_kind(program) or "agent", set)
end

function ui.identity(name, program, icons)
  if not name or name == "" then return "" end
  return ui.identity_glyph(program or name, icons) .. " " .. ui.display(name)
end

-- A process table mixes shells and agents with ordinary executables.
function ui.process_name(name, icons)
  local kind = ui.program_kind(name)
  if kind then return ui.identity(name, kind, icons) end
  return name
end

-- Mark the prefix on a rendered byline as display-only for text selection.
function ui.identity_span(rendered, style)
  local gap = rendered:find(" ", 1, true)
  return { rendered, style or "info", copy_skip = gap and ui.width(rendered:sub(1, gap - 1)) == 1 and gap or nil }
end

-- Prefer the terminal's application report over node, python or a login shell.
local function reported_agent(status)
  for _, record in ipairs(status and status.records or {}) do
    local kind = ui.program_kind(record.effective_app) or ui.program_kind(record.app)
    if agents[kind] then return kind end
  end
end

function ui.pane_program(host, block)
  if not (host.block and host.block.call and block and block.block_id) then return end
  if block.creator_name and block.creator_name ~= terminal then return end
  local args = { block_id = block.block_id }
  local ok, status = pcall(host.block.call, terminal, "program_status", args)
  local agent = ok and type(status) == "table" and reported_agent(status)
  if agent then return agent end
  local live, process = pcall(host.block.call, terminal, "process", args)
  local fg = live and type(process) == "table" and process.foreground
  if type(fg) == "table" then return ui.program_kind(fg.name) end
end

local viewers = { ["rex-files"] = true, ["rex-git-log"] = true, ["rex-commit"] = true, ["rex-tasks"] = true,
  ["rex-activity"] = true, ["rex-browser"] = true, ["rex-notes"] = true, ["rex-ui"] = true }

-- Native titles share one separator and stay on one line, including remote data.
function ui.pane_title(title, ...)
  local parts = { title }
  for i = 1, select("#", ...) do
    local value = select(i, ...)
    if value and value ~= "" then parts[#parts + 1] = tostring(value) end
  end
  return ui.fit_head(ui.display(table.concat(parts, " · ")), 72)
end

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
  local agent = reported_agent(status)
  for _, report in ipairs(status.records or {}) do
    local name = report.effective_app or report.app
    if viewers[name] or viewers[report.app] then return end
  end
  local process = host.block.call(terminal, "process", { block_id = id })
  local fg = process and process.foreground
  if not fg and not agent then return end
  local name = fg and fg.name or ""
  if name == "rex" then return end
  local kind = ui.program_kind(name)
  agent = agent or (agents[kind] and kind)
  if id == origin or agent or kind == "shell" then
    local program = agent or name
    return { id = id, label = label ~= "" and label or program, program = program, agent = agent }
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
  local items = {}
  for _, block in ipairs(blocks) do
    if window and block.window_id == window and block.placement == "placed" and (not only or only == block.block_id) then
      local item = destination(host, block, origin)
      if item then
        -- Start the picker on the opener without bypassing other eligible panes.
        if item.id == origin then table.insert(items, 1, item) else items[#items + 1] = item end
      end
    end
  end
  return items, nil, #items == 1 and items[1] or nil
end

function ui.send_label(app)
  local host = app.host or rex
  if host and host.session and host.session.list_blocks and host.args and host.block and host.block.call then
    local _, _, target = targets(host)
    if target then return "Send to " .. ui.fit_head(ui.identity(target.label, target.program, app.icons), 28) end
  end
  return "Send to work pane"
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
  local _, focus_err = ui.focus_pane(host, id)
  return true, focus_err
end

-- Ask only when there is no unique destination. The owner stays mounted
-- behind the card, with its own focus, filter, cursor and scroll position.
function ui.pick_work_pane(app, items, choose, cancel)
  local width = 32
  for _, item in ipairs(items) do
    width = math.max(width, ui.width(item.label) + ui.width(item.program) + 21)
  end
  local list = ui.list{
    items = items, open_on_click = true, wheel_select = true, scrollbar = true,
    search_text = function(item) return item.label .. " " .. item.program .. " " .. item.id end,
    draw_item = function(item, w, selected, focus)
      local id, label = item.id:sub(-6), ui.identity(item.label, item.program, app.icons)
      local detail = item.program .. "  " .. id
      if ui.width(detail) + math.min(12, ui.width(label)) + 3 > w then detail = id end
      return ui.list_row(w, { label = label, detail = detail }, selected, focus)
    end,
    on_open = function(_, item) app:pop() choose(item) end,
  }
  local picker = ui.app{
    card_title = "Paste into work pane", body = list, focus = list, search = list,
    icons = app.icons, show_search = true, close_hint = false, footer_lines = 1, footer_divider = false,
    on_key = function(_, key)
      if key == "quit" and list.query == "" and cancel then cancel() end
    end,
    hints = function()
      return { { "↵", "Paste", "success", action = "open" },
        list.query ~= "" and ui.clear_filter_hint or { "Esc", "Cancel", "muted", action = "quit" } }
    end,
  }
  return app:card(picker, function(_, w, h)
    local border = w >= 18 and h >= 5
    return math.min(w, width), #items + 2, border
  end, { max_width = 68, min_height = math.min(6, #items + 4), max_height = "60%" })
end

function ui.copy_selection(app, focus, send)
  local field = focus and focus.cell_editor and focus.cell_editor.field or focus
  local text = field and field.selected_text and field:selected_text()
  local empty
  if not text then text, empty = app:selected_value() end
  if not text or text == "" then app.edit_notice = empty or "Nothing selected" return end
  return app:copy_value(text, { send = send, describe = true })
end

-- Selection shortcuts and plugin commands (copy URL, SHA, etc.) share the
-- clipboard, destination picker, paste checks and notice lifetime.
local function transfer(app, text, options, exec)
  local host = app.host or rex
  local copied, copy_err = ui.copy_text(text, host, exec)
  if not options.send then
    -- Name what was copied; the footer trims a long value.
    local label = options.label or (options.describe and text:match("^[^\r\n]*"))
    if copied then app:notify(label and "Copied " .. label or "Copied", "success")
    else app:notify(copy_err or "Cannot copy selection", "error") end
    return
  end
  local function feedback(message, kind)
    app:notify(message, { kind = kind or "warning", ttl = 5 })
  end
  local function finish(id)
    local sent, err = paste(host, id, text)
    if sent then
      local message = copied and "Copied and pasted" or "Pasted · clipboard unavailable"
      feedback(message .. (err and " · " .. err or ""), copied and not err and "success" or "warning")
    else
      feedback((copied and "Copied · " or "") .. (err or "Could not paste"))
    end
  end
  local items, err, preferred = targets(host)
  if preferred then finish(preferred.id) return end
  if not items or #items == 0 then
    feedback((copied and "Copied · " or "") .. (err or "No work pane in this tab"))
    return
  end
  ui.pick_work_pane(app, items, function(item)
    local valid, failure = targets(host, item.id)
    if valid and valid[1] then finish(item.id)
    else feedback(failure or "Work pane no longer available") end
  end, function()
    if copied then feedback("Copied, nothing sent", "info")
    else feedback(copy_err or "Nothing sent") end
  end)
end

function ui.copy_value(app, text, options)
  if text == nil or text == "" then return app:notify("Nothing selected", "warning") end
  return app:effect("clipboard", function(exec)
    transfer(app, tostring(text), options or {}, exec)
  end, { quiet = true })
end

function ui.selection_shortcuts(source, send_with_ctrl_p)
  local result = { title = source.title }
  for _, row in ipairs(source) do result[#result + 1] = row end
  result[#result + 1] = { section = "Selection" }
  result[#result + 1] = { "Ctrl+C", "Copy text or the current item", short = "Copy" }
  result[#result + 1] = { send_with_ctrl_p and "Ctrl+P" or "Ctrl+V", "Paste selection into the work pane",
    short = "Send to work pane", alias = send_with_ctrl_p and "Ctrl+V" or nil }
  return result
end
