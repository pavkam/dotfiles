local ui = ...
local G = ui.glyphs
local terminal = "com.superlogical.terminal"
local agents = { codex = true, claude = true, opencode = true, gemini = true, aider = true,
  copilot = true, crush = true, pi = true, vibe = true, cursor = true }
local shells = { sh = true, bash = true, zsh = true, fish = true, dash = true, nu = true, pwsh = true }
local aliases = { ["claude-code"] = "claude", ["claude code"] = "claude", ["codex-cli"] = "codex",
  ["gemini-cli"] = "gemini", ["github-copilot"] = "copilot", ["copilot-cli"] = "copilot",
  ["mistral-vibe"] = "vibe", ["cursor-agent"] = "cursor", ["opencode-cli"] = "opencode", terminal = "shell" }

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

-- The harness glyph and the room it needs, for text after it.
function ui.identity_icon(program, icons)
  local set = icons == false and "unicode" or nil
  return ui.Glyph(ui.program_kind(program) or "agent"):pad(set)
end

function ui.identity(name, program, icons)
  if not name or name == "" then return "" end
  return ui.identity_icon(program or name, icons) .. ui.display(name)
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
  -- The glyph and all the room after it are display only: a glyph may want more than one space.
  local stop = gap and (rendered:find("[^ ]", gap) or #rendered + 1) - 1
  return { rendered, style or "info", copy_skip = gap and ui.width(rendered:sub(1, gap - 1)) == 1 and stop or nil }
end

-- Prefer the terminal's application report over node, python or a login shell.
local function reported_agent(status)
  for _, record in ipairs(status and status.records or {}) do
    local kind = ui.program_kind(record.effective_app) or ui.program_kind(record.app)
    if agents[kind] then return kind end
  end
end

-- The agent of a report that does not say whose it is.
local function unowned_agent(status)
  local open = {}
  for _, report in ipairs(status.records or {}) do if not report.owner then open[#open + 1] = report end end
  return reported_agent{ records = open }
end

-- The agent that a pane runs now and its process ID, or nil. A report without an
-- owner belongs to whatever runs in front, but not to the shell that an agent
-- has left behind.
local function live_agent(status, process)
  local agent, pid = ui.running_agent(status, process)
  if agent then return agent, pid end
  local fg = process.foreground
  if ui.program_kind(fg.name) == "shell" then return end
  agent = unowned_agent(status)
  if agent then return agent, fg.pid end
end

-- What a pane runs, to be stored with a name: an agent or a shell, and nil for
-- anything else or when Rex does not tell. A stored program is final, while
-- ui.agent still finds the harness for a name without one.
function ui.pane_program(host, block)
  if not (host.block and host.block.call and block and block.block_id) then return end
  if block.creator_name and block.creator_name ~= terminal then return end
  local function ask(method)
    local ok, reply = pcall(host.block.call, terminal, method, { block_id = block.block_id })
    return ok and type(reply) == "table" and reply or nil
  end
  local process = ask("process")
  if not process or type(process.foreground) ~= "table" then return end
  local status = ask("program_status")
  local agent = live_agent(status or {}, process)
  if agent then return agent end
  -- An agent under another name could be above the shell: Rex gave no reports, or
  -- one that does not say whose it is.
  if not status or unowned_agent(status) then return end
  return ui.program_kind(process.foreground.name)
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
  return ui.fit_head(ui.display(table.concat(parts, " " .. G.sep:pad())), 72)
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
-- Returns the pane, or nil and whether it could not be checked: Rex did not
-- answer, or an agent has no process to know it by.
local function destination(host, block, origin)
  local id = block.block_id
  if id == host.block_id or block.creator_name ~= terminal then return end
  local label = block.label or ""
  if label:match("^task%-") or label:match("^media%-") then return end
  local function ask(method)
    local ok, reply = pcall(host.block.call, terminal, method, { block_id = id })
    return ok and type(reply) == "table" and reply or nil
  end
  local status = ask("program_status")
  if not status then return nil, true end
  for _, report in ipairs(status.records or {}) do
    local name = report.effective_app or report.app
    if viewers[name] or viewers[report.app] then return end
  end
  local process = ask("process")
  local fg = process and process.foreground
  if type(fg) ~= "table" then return nil, true end
  local name = fg.name or ""
  if name == "rex" then return end
  local kind = ui.program_kind(name)
  local agent, pid = live_agent(status, process)
  if agent and not pid then return nil, true end
  if id == origin or agent or kind == "shell" then
    local program = agent or name
    label = label ~= "" and label or program
    return { id = id, label = label, program = program, agent = agent or nil, pid = agent and pid or nil }
  end
end

-- The panes of this tab that can receive text, an error, the only one there is,
-- and whether some could not be checked. With one of those, no other pane is
-- taken for the only one.
local function targets(host, only)
  local result, err = host.session.list_blocks{}
  if not result then return nil, err end
  local blocks, window = result.blocks or {}, nil
  for _, block in ipairs(blocks) do
    if block.block_id == host.block_id and block.placement == "placed" then window = block.window_id break end
  end
  local origin = host.args.work_block or host.args.source_block
  local items, unchecked = {}, false
  for _, block in ipairs(blocks) do
    if window and block.window_id == window and block.placement == "placed" and (not only or only == block.block_id) then
      local item, unknown = destination(host, block, origin)
      unchecked = unchecked or unknown == true
      if item then
        -- Start the picker on the opener without bypassing other eligible panes.
        if item.id == origin then table.insert(items, 1, item) else items[#items + 1] = item end
      end
    end
  end
  return items, nil, #items == 1 and not unchecked and items[1] or nil, unchecked
end

-- The name of a pane that can receive text. Agents look as they do everywhere.
-- In a narrow width the name matters more than its icon.
local function target_name(app, item, width)
  if item.agent then
    return ui.agent({ name = item.label, program = item.agent, icons = app.icons }, { width = width })[1]
  end
  local name = ui.identity(item.label, item.program, app.icons)
  if not width or ui.width(name) <= width then return name end
  local label = ui.text(item.label)
  local icon = ui.width(name) - ui.width(label)
  return ui.fit_head(width - icon < math.min(6, ui.width(label)) and label or name, width)
end

-- The one pane that a send goes to, or nil when there is none or a choice.
function ui.send_target(host)
  if host and host.session and host.session.list_blocks and host.args and host.block and host.block.call then
    return (select(3, targets(host)))
  end
end

-- For a query of the page being drawn, which looks once. What it names is only
-- shown: a send looks at the panes again.
function ui.send_target_query(host)
  return { key = { "ui.send_target" }, keep = 30, refresh = false,
    fetch = function() return { target = ui.send_target(host) } end }
end

-- With a width the label keeps as much of the name as fits.
function ui.send_label(app, target, width)
  if not target then return "Send to work pane" end
  local label = "Send to " .. ui.fit_head(target_name(app, target), 28)
  if not width or ui.width(label) <= width then return label end
  return "To " .. target_name(app, target, math.max(1, width - 3))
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
function ui.pick_work_pane(app, items, choose, cancel, title)
  local width = 32
  for _, item in ipairs(items) do
    width = math.max(width, ui.width(item.label) + ui.width(item.program) + 21)
  end
  local list = ui.list{
    items = items, open_on_click = true, wheel_select = true, scrollbar = true,
    search_text = function(item) return item.label .. " " .. item.program .. " " .. item.id end,
    draw_item = function(item, w, selected, focus)
      local id, label = item.id:sub(-6), target_name(app, item)
      local detail = item.program .. "  " .. id
      if ui.width(detail) + math.min(12, ui.width(label)) + 3 > w then detail = id end
      return ui.list_row(w, { label = label, detail = detail }, selected, focus)
    end,
    on_open = function(_, item) app:pop() choose(item) end,
  }
  local picker = ui.app{
    card_title = title or "Paste into work pane", body = list, focus = list, search = list,
    icons = app.icons, show_search = true, close_hint = false, footer_lines = 1, footer_divider = false,
    on_key = function(_, key)
      if key == "quit" and list.query == "" and cancel then cancel() end
    end,
    hints = function()
      return { { tostring(G.key_enter), "Paste", "success", action = "open" },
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
  return app:copy_value(text, { send = send, describe = true, target = send and app.named_target or nil })
end

-- Whether the page that asked is still there. A viewer that waits to close is not.
local function still_open(page)
  while page.parent_page do
    local found = false
    for _, child in ipairs(page.parent_page.pages) do found = found or child == page end
    if not found or page.closed then return false end
    page = page.parent_page
  end
  return not page.closed and not page.closing
end

-- The page the user sees, for news that must not get lost.
local function visible_page(page)
  while page.parent_page do page = page.parent_page end
  while #page.pages > 0 do page = page.pages[#page.pages] end
  return page
end

-- An agent that was started again in the same pane is another one.
local function same_target(a, b)
  return a.id == b.id and a.program == b.program
    and (not (a.agent or b.agent) or a.pid ~= nil and a.pid == b.pid)
end

-- The second half of a send, inside its mutation: look at the panes right now,
-- then paste and focus. input.target is the pane that the user saw named, and
-- input.chosen the one they picked. Another one is never taken in its place, also
-- when it is the only one left. Returns { choose = items } to ask, or the news.
local function deliver(app, input)
  local host, chosen = app.host or rex, input.chosen
  -- With another dialog on top, a choice would take its keys and a paste its focus.
  if not still_open(app) or visible_page(app) ~= app then return { quiet = true } end
  local items, err, preferred, unchecked = targets(host, chosen and chosen.id)
  local unknown = unchecked and "The work pane could not be checked. Nothing sent" or nil
  if chosen then
    local found = items and items[1]
    if not found then return { text = err or unknown or "Work pane no longer available", bare = true } end
    if not same_target(found, chosen) then
      return { text = "Another program runs in that pane now. Nothing sent", bare = true }
    end
    preferred = found
  elseif not items or #items == 0 then
    return { text = err or unknown or "No work pane in this tab" }
  else
    local moved = input.target and not (preferred and same_target(preferred, input.target))
    if moved or not preferred then return { choose = items, moved = moved } end
  end
  local sent, why = paste(host, preferred.id, input.text)
  if not sent then return { text = why or "Could not paste" } end
  return { sent = true, text = why }
end

local copy

-- What a send came to, or the question where to paste.
local function sent(app, input, result)
  local copied = input.copied
  local function feedback(message, kind) app:notify(message, { kind = kind or "warning", ttl = 5 }) end
  if result.quiet then
    visible_page(app):notify(copied and "Copied, nothing sent" or input.copy_err or "Nothing sent", "info")
  elseif result.choose then
    ui.pick_work_pane(app, result.choose, function(item)
      copy(app, { text = input.text, send = true, chosen = item, copied = copied, copy_err = input.copy_err })
    end, function()
      if copied then feedback("Copied, nothing sent", "info")
      else feedback(input.copy_err or "Nothing sent") end
    end, result.moved and "Work pane changed. Paste into" or nil)
  elseif result.sent then
    local message = copied and "Copied and pasted" or "Pasted" + G.sep + "clipboard unavailable"
    if result.text then message = message + G.sep + result.text end
    feedback(message, copied and not result.text and "success" or "warning")
  else
    feedback((copied and not result.bare and "Copied" + G.sep + "" or "") .. result.text)
  end
end

-- Every copy and paste of a viewer goes through one scope, so an older copy
-- never lands on a newer one. It is a write: nothing cancels it, and a closed
-- viewer waits for it. input.load(exec) fetches a text that is not at hand. If it
-- fails, nothing is copied. A send can go on without the clipboard.
function copy(app, job)
  app.clipboard = app.clipboard or app:mutation{
    scope = "clipboard", closing = "Copying…",
    run = function(exec, input)
      if input.load then
        local text, why = input.load(exec)
        if type(text) ~= "string" or text == "" then return nil, why or "Cannot read the text to copy" end
        input.text = text
      end
      if not input.chosen then
        input.copied, input.copy_err = ui.copy_text(input.text, app.host or rex, exec)
        if not input.copied and not input.send then return nil, input.copy_err or "Cannot copy selection" end
      end
      return input.send and deliver(app, input) or {}
    end,
    on_success = function(result, input)
      if input.send then sent(app, input, result) else input.done() end
    end,
    on_error = function(message, input)
      if input.failed then input.failed() end
      visible_page(app):notify(message, "error")
    end,
  }
  return app.clipboard:run(job)
end

-- Selection shortcuts and plugin commands (copy URL, SHA, etc.) share the
-- clipboard, destination picker, paste checks and notice lifetime. text is a
-- string, or { text = shown, load = function(exec) } for one to be fetched.
function ui.copy_value(app, text, options)
  options = options or {}
  local load = type(text) == "table" and text.load or nil
  if type(text) == "table" then text = text.text end
  if not load and (text == nil or text == "") then return app:notify("Nothing selected", "warning") end
  local job = { text = tostring(text or ""), load = load, send = options.send, target = options.target }
  function job.done()
    -- Name what was copied; the footer trims a long value.
    local label = options.label or (options.describe and job.text:match("^[^\r\n]*"))
    app:notify(label and "Copied " .. label or "Copied", "success")
  end
  return copy(app, job)
end

-- Cut only what is on the clipboard. The copy runs in the background, so the
-- text goes afterwards, and stays when the field was used meanwhile. focus is
-- the widget with the keyboard, field the one in it that holds the selection.
function ui.cut_selection(app, focus, field)
  if field.cutting then return true end
  local part, text = field.active or field, field:selected_text()
  local touched = part.touched
  field.cutting = true
  return copy(app, { text = text, failed = function() field.cutting = nil end, done = function()
    field.cutting = nil
    if still_open(app) and (field.active or field) == part and part.touched == touched
      and part:selected_text() == text and focus:handle("backspace") then
      app:notify("Cut", "success")
    else
      visible_page(app):notify("Copied, but not cut: the text was edited meanwhile", "warning")
    end
  end })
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
