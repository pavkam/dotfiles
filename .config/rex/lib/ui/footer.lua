local ui = ...

-- The key legend, notices and divider at the bottom of every screen.
local G = ui.glyphs
local single_row_hints = 8

-- What depends on the icon set is built again when the set changes.
local function per_icon_set(build)
  local built, built_for
  return function()
    local set = ui.icon_set()
    if built_for ~= set then built, built_for = build(), set end
    return built
  end
end

local separators = per_icon_set(function()
  local hint, roomy = " " .. G.bullet .. " ", "  " .. G.bullet .. "  "
  return { hint = hint, roomy = roomy, hint_width = ui.width(hint), extra_gap = ui.width(roomy) - ui.width(hint) }
end)

-- A literal piece of text as a Lua pattern.
local function plain(text) return (text:gsub("%p", "%%%0")) end

-- A glyph as the replacement text of gsub.
local function as_replacement(glyph) return (tostring(glyph):gsub("%%", "%%%%")) end

-- The letter of a Ctrl key as a label writes it ("⌃R"), or nil. class: a pattern class, "%u" by default.
function ui.ctrl_letter(label, class)
  return tostring(label):match("^" .. plain(tostring(G.key_ctrl)) .. "(" .. (class or "%u") .. ")$")
end

-- One key notation for footers, help and the palette: ⌃X, ↵, Esc, Tab, and ⌥X only on macOS.
-- Set ui.mac to override the platform guess.
local function detect_mac()
  local getenv = os and os.getenv or function() end
  return getenv("__CF_USER_TEXT_ENCODING") ~= nil or (getenv("HOME") or ""):match("^/Users/") ~= nil
end

-- Footers format every hint on every frame, so remember each result per platform.
local key_labels = { [true] = {}, [false] = {} }
function ui.key_label(key)
  key = tostring(key or "")
  if ui.mac == nil then ui.mac = detect_mac() end
  local set = ui.icon_set()
  local cache = key_labels[not not ui.mac]
  if cache.set ~= set then cache.set, cache.labels = set, {} end
  local label = cache.labels[key]
  if label then return label end
  local ctrl, alt, enter = as_replacement(G.key_ctrl), as_replacement(G.key_alt), as_replacement(G.key_enter)
  label = ui.display(key):gsub("Ctrl%+", ctrl):gsub("Control%+", ctrl)
  if ui.mac then label = label:gsub("Alt%+", alt):gsub("Option%+", alt) end
  label = label:gsub("%f[%w]Enter%f[%W]", enter):gsub("%f[%w]Return%f[%W]", enter)
    :gsub(plain(tostring(G.key_escape)), "Esc"):gsub("%f[%w]Escape%f[%W]", "Esc")
  cache.labels[key] = label
  return label
end

-- Core commands use priority 0. Other priorities run from 1 (essential)
-- to 3 (optional reminders), with later hints yielding first.
function ui.hint_priority(hint)
  if hint.priority then return hint.priority end
  local key = ui.key_label(hint[1])
  if key == "Esc" or key == ui.key_label("Ctrl+R") then return 0 end
  if key == "F3" or key == ui.key_label("Enter") or hint.checked ~= nil then return 1 end
  if hint.reminder then return 3 end
  return 2
end

-- Add only missing commands. Keep contextual labels such as Esc Clear filter
-- and never mutate a caller's shared hints when switching views.
function ui.with_core_hints(hints, close, refresh, details)
  for _, hint in ipairs(hints) do
    local key = ui.key_label(hint[1])
    if key:match("^Esc") then close = false end
    if key == ui.key_label("Ctrl+R") or hint.action == "refresh" then refresh = false end
  end
  if not close and not refresh and not details then return hints end
  local result = {}
  for i, hint in ipairs(hints) do result[i] = hint end
  if close then result[#result + 1] = ui.close_hint end
  if refresh then result[#result + 1] = ui.refresh_hint end
  if details then result[#result + 1] = ui.details_hint end
  return result
end

function ui.toggle_mark(checked)
  return tostring(checked and G.dot or G.idle)
end

-- A false state is still a toggle. Only nil uses the ordinary shortcut ink.
function ui.shortcut_style(checked, ink)
  if checked ~= nil then return "1;" .. (checked and ui.theme.success or ui.theme.warning) end
  return ink == "danger" and "1;" .. ui.theme.danger or ui.theme.key
end

-- Actions leads, followed by navigation, then core commands (F keys in numerical order).
local footer_order = per_icon_set(function()
  return { [ui.key_label("Ctrl+P")] = 1, Tab = 2, ["/"] = 3, Type = 3, [ui.key_label("Enter")] = 5, Esc = 6 }
end)
local arrows = per_icon_set(function()
  return { tostring(G.arrow_up), tostring(G.arrow_down), tostring(G.arrow_left), tostring(G.arrow_right) }
end)
local function footer_rank(key, number)
  local order = footer_order()
  if order[key] then return order[key] end
  for _, arrow in ipairs(arrows()) do
    if key:find(arrow, 1, true) then return 4 end
  end
  return number and 7 or 8
end

-- Measure terminal cells once. Drawing and mouse hits use the same column starts.
local function footer_group(hint, columns, order)
  local key = ui.key_label(hint[1])
  local number = tonumber(key:match("^F(%d+)$"))
  local label = ui.display(hint.short or hint[2])
  if hint.action then label = ui.caption(label) end
  local prefix = ui.fit_head(key, columns)
  local spans = { { prefix, ui.shortcut_style(hint.checked, hint[3]) } }
  local cells = ui.width(prefix)
  local room = columns - cells - 1
  if room > 0 then
    label = ui.fit_head(label, room)
    cells = cells + 1 + ui.width(label)
    spans[2], spans[3] = " ", label
  end
  return { spans = spans, width = cells, prefix = ui.width(prefix), hint = hint, order = order, number = number,
    rank = footer_rank(key, number), priority = ui.hint_priority(hint) }
end

local function add_cells(row, node)
  row[#row + 1], row.cells = node, row.cells + node.width
end

-- A footer row knows how many cells it uses, so the counter can share the last one.
local function footer_row(spans)
  local row = ui.row{ height = 1, cells = 0 }
  if spans then add_cells(row, ui.label{ spans = spans, width = ui.measure(spans) }) end
  return row
end

local function footer_columns(groups, across, columns, last_limit, dense)
  -- Right-align shortcuts in each column so captions share a left edge.
  local prefixes, widths, starts = {}, {}, { 1 }
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    prefixes[col] = math.max(prefixes[col] or 0, group.prefix)
  end
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    group.indent = prefixes[col] - group.prefix
    widths[col] = math.max(widths[col] or 0, group.indent + group.width)
  end
  local separator = separators()
  for col = 2, across do starts[col] = starts[col - 1] + widths[col - 1] + separator.hint_width end
  local roomy = dense and across > 1
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    local limit = i == #groups and last_limit or columns
    local spare = limit - (starts[col] + group.indent + group.width - 1)
    if spare < 0 then return end
    if spare < separator.extra_gap * (col - 1) then roomy = false end
  end
  if roomy then
    for col = 2, across do starts[col] = starts[col] + separator.extra_gap * (col - 1) end
  end
  return starts, roomy and separator.roomy or separator.hint
end

local function footer_grid(groups, columns, last_limit, max_rows, dense)
  local n = #groups
  -- Within the fewest readable rows, try the most even split first (e.g. 6 + 6).
  for rows = 1, math.min(n, max_rows) do
    local most = rows == 1 and n or math.floor((n - 1) / (rows - 1))
    for across = math.ceil(n / rows), most do
      local starts, separator = footer_columns(groups, across, columns, last_limit, dense)
      if starts then return across, starts, separator end
    end
  end
end

-- Route clicks through the same binding as the key, including field-specific
-- overrides. A hint with its own action always takes precedence.
local footer_keys = per_icon_set(function()
  return { [ui.key_label("Enter")] = "\r", Tab = "\t", [tostring(G.arrow_down)] = "[B", [tostring(G.arrow_up)] = "[A" }
end)
local function footer_hit(options, hint, row, first, last)
  if not options.hits then return end
  local label = ui.key_label(hint[1])
  local action = hint.action or (label == "Esc" and "quit" or nil)
  local key = footer_keys()[label] or label:match("^F%d+$")
  local letter = ui.ctrl_letter(label)
  if letter then key = string.char(letter:byte() - 64) end
  if action or key then
    options.hits[#options.hits + 1] = { row = row, first = first, last = last,
      action = action, key = key or hint[1] }
  end
end

local function footer_hints(hints, columns, options, count_width, max_rows, spare_rows)
  local dense = #hints > single_row_hints
  local groups = {}
  if options.order then
    -- A curated bar uses the same compact names at every width.
    local by_key = {}
    for _, hint in ipairs(hints) do
      if not hint.menu_only then by_key[ui.key_label(hint[1])] = hint end
    end
    for i, key in ipairs(options.order) do
      local hint = by_key[ui.key_label(key)]
      if hint then groups[#groups + 1] = footer_group(hint, columns, i) end
    end
    max_rows = spare_rows or max_rows
  else
    for i, hint in ipairs(hints) do
      if not hint.menu_only then groups[#groups + 1] = footer_group(hint, columns, i) end
    end
    table.sort(groups, function(a, b)
      if a.rank ~= b.rank then return a.rank < b.rank end
      if a.rank == 7 and a.number ~= b.number then return a.number < b.number end
      return a.order < b.order
    end)
  end
  local limit = math.max(0, columns - count_width - (count_width > 0 and 1 or 0))
  local actions = groups[1] and groups[1].hint.action == "palette" and groups[1].hint
  local reserve = actions and 0 or 2
  local across, starts, gap, more
  while #groups > 0 do
    across, starts, gap = footer_grid(groups, columns, limit - (more and reserve or 0), max_rows, dense)
    if across then break end
    -- A core command may have a whole row but still collide with the counter.
    -- Keep its clickable key when its label alone would force it off the bar.
    local last = groups[#groups]
    if last.priority == 0 and last.width > limit then
      local cells = ui.width(ui.key_label(last.hint[1]))
      if cells <= limit then
        groups[#groups] = footer_group(last.hint, cells, last.order)
        across, starts, gap = footer_grid(groups, columns, limit, max_rows, dense)
        if across then break end
      end
    end
    -- Drop the least important hint first, the later one on a tie, keeping Actions to the end
    -- and stateful controls ahead of plain hints of the same priority.
    local drop
    for i = #groups, 1, -1 do
      local group, best = groups[i], drop and groups[drop]
      if group.hint.action ~= "palette" and (not best or group.priority > best.priority
        or (group.priority == best.priority and best.hint.checked ~= nil and group.hint.checked == nil)) then
        drop = i
      end
    end
    drop = drop or #groups
    if groups[drop].priority <= 1 and spare_rows and spare_rows > max_rows then
      -- Essential hints may take the rows held back for short panes before any is dropped.
      max_rows, spare_rows = spare_rows, nil
    elseif groups[drop].hint.checked ~= nil and groups[#groups].hint.checked ~= nil then
      -- Fit the final toggle next to the counter before dropping it.
      if last.width > limit and limit >= ui.width(ui.key_label(last.hint[1])) + 2 then
        groups[#groups] = footer_group(last.hint, limit, last.order)
      end
      across, starts, gap = footer_grid(groups, columns, limit, max_rows, dense)
      if across then more = false break end
      table.remove(groups, drop)
      more = true
    else
      table.remove(groups, drop)
      more = true
    end
  end
  local lines, used = {}, 0
  local separator = gap or separators().hint
  local gap_width = ui.width(separator)
  for i, group in ipairs(groups) do
    local col = (i - 1) % across + 1
    if col == 1 then lines[#lines + 1], used = footer_row(), 0 end
    local row, x = lines[#lines], starts[col] + group.indent
    if col > 1 then
      add_cells(row, ui.spacer{ width = starts[col] - used - 1 - gap_width })
      add_cells(row, ui.label{ text = { separator, "muted" }, width = gap_width })
    end
    add_cells(row, ui.spacer{ width = group.indent })
    add_cells(row, ui.label{ spans = group.spans, width = group.width })
    used = x + group.width - 1
    footer_hit(options, group.hint, #lines, x, used)
  end
  if #lines == 0 then
    if actions and columns >= 2 then
      footer_hit(options, actions, 1, 1, 2)
      return { footer_row{ { ui.key_label(actions[1]), "key" } } }
    end
    return { footer_row(more and limit > 0 and { { "…", "muted" } } or nil) }
  end
  if more and not actions then add_cells(lines[#lines], ui.label{ text = { " …", "muted" }, width = 2 }) end
  return lines
end

-- Plan the footer first so the caller can size its scrollable viewport.
-- Returns one node per row, with the cells that it uses.
function ui.footer(columns, options)
  local count_width = options.count_width or 0
  local hints = options.hints or {}
  local toggles = options.toggles or {}
  if #toggles > 0 or options.palette then
    local ordered = options.palette
      and { type(options.palette) == "table" and options.palette or ui.actions_hint } or {}
    for _, hint in ipairs(toggles) do ordered[#ordered + 1] = hint end
    for _, hint in ipairs(hints) do
      if not options.palette or hint.action ~= "palette" then ordered[#ordered + 1] = hint end
    end
    hints = ordered
  end
  local available = columns - count_width - (count_width > 0 and 1 or 0)
  local actions_first = hints[1] and hints[1].action == "palette"
  local actions_key = actions_first and ui.key_label(hints[1][1])
  -- Two footer rows at most; only essential hints may take a third.
  local max_rows = options.wrap and math.min(2, options.max_lines or 3) or 1
  local spare_rows = options.wrap and math.min(3, options.max_lines or 3) or 1
  if actions_first and columns < 2 then return { footer_row() } end
  if actions_first and available < 2 and not (options.wrap and #hints > 1) then
    footer_hit(options, hints[1], 1, 1, 2)
    return { footer_row{ { actions_key, "key" } } }
  end
  if options.message then
    local fit_message = options.fit_message or ui.fit_tail
    -- A message is text in the warning color, or { text = ..., style = role }.
    local styled = type(options.message) == "table"
    local text = ui.display(styled and options.message.text or options.message)
    local tone = ui.theme[styled and options.message.style or "warning"] or ui.theme.warning
    if options.wrap then
      local actions = actions_first and { hints[1] } or {}
      for _, hint in ipairs(hints) do
        if hint.checked ~= nil then actions[#actions + 1] = hint end
      end
      if #actions > (actions_first and 1 or 0) then
        local lines = footer_hints(actions, columns, options, 0, math.max(1, max_rows - 1))
        lines[#lines + 1] = footer_row{ { fit_message(text, available), tone } }
        return lines
      end
    end
    local prefix = {}
    if actions_first then
      prefix[1] = { actions_key, "key" }
      local labelled = ui.width(text) + 12 <= available
        or (options.wrap and ui.width(text) + 4 > available and columns >= 10)
      footer_hit(options, hints[1], 1, 1, labelled and 10 or 2)
      if ui.width(text) + 12 <= available then
        prefix[2], available = " Actions  ", available - 12
      elseif options.wrap and ui.width(text) + 4 > available then
        if columns >= 10 then prefix[2] = " Actions" end
        return { footer_row(prefix), footer_row{ { fit_message(text, available), tone } } }
      elseif available >= 5 then
        prefix[2], available = "  ", available - 4
      else
        return { footer_row{ { actions_key, "key" } } }
      end
    end
    prefix[#prefix + 1] = { fit_message(text, available), tone }
    return { footer_row(prefix) }
  end
  return footer_hints(hints, columns, options, count_width, max_rows, spare_rows)
end

-- The sweep shares the divider's cells, leaving the footer and caret in place.
-- An eased six-cell head crosses the whole width; a spinner at the right end
-- marks a read still running.
function ui.divider_row(phase, spinner)
  return ui.component({ height = 1, transitions = false }, { build = function(_, columns)
    local inset = columns >= 3 and 1 or 0
    local size = columns - inset * 2
    local row = ui.row{ ui.spacer{ width = inset } }
    local tail = spinner and size >= 6
    if tail then size = size - 2 end
    local function track(n) row[#row + 1] = ui.fill{ width = n, style = "divider" } end
    local trail = math.min(6, size)
    local head = phase and phase < 1
      and 1 + math.floor(ui.ease.in_out_cubic(math.max(0, phase)) * (size + trail - 1))
    local first, last = head and math.max(1, head - trail + 1), head and math.min(head, size)
    if not head or first > last then track(size)
    else
      local codes = ui.ramp({ "focus", "accent", "info", "muted" }, trail)
      track(first - 1)
      local comet = {}
      for i = first, last do
        local age = head - i
        comet[#comet + 1] = { age < 3 and "━" or "─", codes[age + 1] }
      end
      row[#row + 1] = ui.label{ spans = comet, width = #comet }
      track(size - last)
    end
    if tail then row[#row + 1] = ui.label{ spans = { " ", { spinner, "accent" } }, width = 2 } end
    row[#row + 1] = ui.spacer{ width = inset }
    return row
  end })
end

-- Put the planned footer under the body, its counter at the right edge.
function ui.place_footer(frame, rows, columns, footer, counter, divider)
  local divider_row = rows - #footer
  if divider then frame[divider_row] = ui.compose(ui.divider_row(), columns, 1)[1] end
  for index, row in ipairs(footer) do
    row.width = math.min(columns, row.cells)
    local line, cells = row, row.cells
    if index == #footer and counter and counter ~= "" then
      local text = ui.fit_tail(ui.display(counter), columns - row.cells)
      line, cells = ui.row{ row, ui.spacer{}, ui.label{ text = { text, "muted" }, width = ui.width(text) } }, columns
    end
    frame[divider_row + index] = ui.compose(line, math.min(columns, cells), 1)[1]
  end
end
