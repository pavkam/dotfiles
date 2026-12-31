local ui = ui or dofile(rex.args.ui_path or os.getenv("HOME") .. "/.config/rex/lib/ui.lua")
local panes = ui:viewer_panes(rex)
local unpack = table.unpack or unpack

local agents = {
  codex = { label = "Codex", icon = "codex", style = "accent" },
  claude = { label = "Claude Code", icon = "claude", style = "yellow" },
  opencode = { label = "OpenCode", icon = "opencode", style = "green" },
  cursor = { label = "Cursor", icon = "cursor", style = "magenta" },
}
local periods = {
  { "Today", "today", 6 }, { "7 days", "week", 7 }, { "Month", "month", 7 },
}
local scales = {
  { 500e6, 1e9, "B" }, { 500e3, 1e6, "M" }, { 1e3, 1e3, "K" },
}

local function format_total(total)
  for _, scale in ipairs(scales) do
    if total >= scale[1] then return ("%.1f%s"):format(total / scale[2], scale[3]) end
  end
  return ("%.0f"):format(total)
end

local function allowance_style(remaining)
  if remaining <= 10 then return "danger" end
  if remaining <= 25 then return "warning" end
  return "success"
end

local scan = assert(loadfile(ui.plugin_dir() .. "scan.lua"))(rex, agents, ui.local_time)
local where
if not ui.remote then where = ui.host.here(rex) end
local function host_badge(available)
  if not where then return {} end
  return ui.host.badge(where, math.max(available + 4, ui.host.badge_min), nil, "This machine")
end
local function updated_status()
  return ui.status{ left = function()
    local at = scan.updated()
    if not at then return {} end
    return { { ui.padded_icon("time"), "accent" }, { ui.local_time(at, "Updated %H:%M"), "muted" } }
  end }
end
local header = ui.rule{ badge = host_badge }
if ui.remote then
  header.effect = function(_, exec)
    where = ui.host.here{ exec = exec }
    return true
  end
end
local updated = updated_status()

local billing_types = {
  api_key = { "key", "yellow", "API key" },
  subscription = { "subscription", "success", "Plan" },
  signed_out = { "agent", "muted" },
  provider = { "host", "accent" },
  info = { "info", "muted" },
  unavailable = { "warning", "warning" },
}

local function billing_lines(row, width, compact)
  if not row or row.allowance_pending then return {} end
  local kind = billing_types[row.billing] or billing_types.unavailable
  local label = row.quota_note ~= "" and row.quota_note or "Subscription"
  local icon = ui.padded_icon(kind[1])
  local room = math.max(1, width - ui.width(icon))
  if compact and ui.width(label) > room then
    if row.billing == "subscription" and #row.windows == 0 then return {} end
    if not kind[3] or ui.width(kind[3]) > room then return {} end
    label = kind[3]
  end
  local lines = {}
  for i, line in ipairs(ui.wrap_words(label, room)) do
    lines[i] = { { i == 1 and icon or "", kind[2], width = ui.width(icon) }, { line, "muted" } }
  end
  return lines
end

local function place_billing(row, width)
  local room = width - ui.width(ui.padded_icon("time") .. "Updated 00:00") - 2
  updated.right = nil
  if not updated.hidden and room > 0 then updated.right = billing_lines(row, room, true)[1] end
end

local function limit_text(window)
  local remaining = ("%g%% left"):format(window.remaining)
  local reset = ui.local_time(window.reset, "Resets %b %d %H:%M")
  return remaining, reset
end

local function allowance_lines(row, width)
  local label_width, value_width = 0, 0
  for _, window in ipairs(row.windows) do
    local remaining = limit_text(window)
    label_width = math.max(label_width, ui.width(window.label))
    value_width = math.max(value_width, ui.width(remaining))
  end
  local lines = {}
  for _, window in ipairs(row.windows) do
    local remaining, reset = limit_text(window)
    local style = allowance_style(window.remaining)
    local inline = reset and width >= label_width + value_width + ui.width(reset) + 16
    local room = width - (inline and ui.width(reset) + 2 or 0)
    local bar
    if room >= value_width + 13 then
      bar = ui.gauge_spans(room, window.remaining / 100, {
        label = window.label, label_width = math.min(label_width, room - value_width - 8),
        value = remaining, value_width = value_width, value_style = style, style = style,
      })
    else
      bar = { { ui.fit_head(window.label, math.max(0, room - value_width - 1)), "muted" }, { " " .. remaining, style } }
    end
    lines[#lines + 1] = bar
    if inline then bar[#bar + 1] = { "  " .. reset, "muted" }
    elseif reset then lines[#lines + 1] = { { reset, "muted" } } end
  end
  return lines
end

local function copy_usage(row)
  if not row then return nil, "No agent selected" end
  if row.history_pending and row.allowance_pending then return nil, "No usage data yet" end
  local lines = { row.label }
  for _, period in ipairs(periods) do
    local total = row[period[2]]
    if total ~= nil then
      lines[#lines + 1] = ("%s\t%.0f %s"):format(period[1], total, row.unit)
    end
  end
  if row.history_note ~= "" then lines[#lines + 1] = row.history_note end
  if #row.windows == 0 and row.quota_note ~= "" then lines[#lines + 1] = row.quota_note end
  for _, text in ipairs({ row.history_kept, row.allowance_kept }) do
    if text ~= "" then lines[#lines + 1] = text end
  end
  for _, window in ipairs(row.windows) do
    local remaining, reset = limit_text(window)
    lines[#lines + 1] = table.concat({ window.label, remaining, reset }, "\t")
  end
  return table.concat(lines, "\n")
end

if rex.args.detail_agent then
  local details = assert(loadfile(ui.plugin_dir() .. "details.lua"))
  return details(ui, {
    id = assert(agents[rex.args.detail_agent] and rex.args.detail_agent),
    header = header, updated = updated, scan = scan, copy = copy_usage,
    format = format_total, allowance_lines = allowance_lines,
    place_billing = place_billing, billing_lines = billing_lines,
  })
end

local function amount(value, row)
  if type(value) == "number" then return format_total(value) end
  return { { row.history_pending and "" or "—", "muted" } }
end

-- The reason stays with the details of the selected agent, so its row carries a mark.
local function agent_label(_, row, width)
  local mark = row.failed and " " .. ui.glyph("warning") or ""
  local icon = width >= 11 and ui.padded_icon(row.icon) or ""
  width = width - ui.width(mark)
  local label = row.id == "claude" and width < 14 and "Claude" or row.label
  local spans = ui.item_summary(icon, row.style, label, nil, width)
  spans[#spans + 1] = { mark, "warning" }
  return spans
end

local columns = { { title = "Agent", key = "label", min = 6, format = agent_label } }
for _, period in ipairs(periods) do
  local title, key, width = unpack(period)
  columns[#columns + 1] = {
    title = title, key = key, min = 5, fit = width, align = "right", format = amount,
  }
end
columns[#columns + 1] = {
  title = "Unit", key = "unit", width = 6, min_columns = 49, sortable = false,
  style = "muted", format = function(value, row) return row.daily and value or "" end,
}
columns[#columns + 1] = {
  title = "Daily trend", key = "peak", width = 12, min_columns = 61, sortable = false,
  format = function(_, row)
    return row.daily and ui.spark_spans(row.daily, #row.daily, { style = row.style, ceiling = row.peak }) or ""
  end,
}
local allowance_index = #columns + 1
local allowance_column = {
  title = "Lowest left", key = "lowest", width = 12, min_columns = 76, align = "right", sortable = false,
  format = function(value, row)
    if value then return { { ("%g%%"):format(value), allowance_style(value) } } end
    return { { row.allowance_pending and "" or "—", "muted" } }
  end,
}

local grid = ui.table{
  items = {}, columns = columns, wheel_select = true,
  loading = true, loading_label = "", empty = "No supported agents found",
}

local daily_plot = ui.bar_chart{
  values = function() return grid:current().daily end,
  gap = function(width) return width >= 56 and 2 or 1 end,
  style = function() return grid:current().style end,
  labels = function(i, width)
    local dates = grid:current().dates
    if width < 20 or not dates[i] then return end
    if i == #dates and width >= 42 then return "Today", "title" end
    return os.date(width >= 48 and "%b %d" or "%d", dates[i])
  end,
}

local function status_lines(row, width)
  local lines = {}
  local function note(text, style)
    if text == "" then return end
    for _, line in ipairs(ui.wrap_text(text, width)) do lines[#lines + 1] = { { line, style or "muted" } } end
  end
  note(row.history_kept, "warning")
  note(row.allowance_kept, "warning")
  note(row.history_note)
  if #row.windows == 0 and not updated.right then
    for _, line in ipairs(billing_lines(row, width)) do lines[#lines + 1] = line end
  end
  for _, line in ipairs(allowance_lines(row, width)) do lines[#lines + 1] = line end
  return lines
end

local details_lines = {}
local notes = ui.rows(function() return details_lines end)
local spacer = ui.label{}
local details = ui.card{
  title = function()
    local row = grid:current()
    if row.daily then return "Daily " .. row.unit end
    return #row.windows > 0 and "Allowance" or row.label
  end,
  right = function()
    local row = grid:current()
    return row.daily and { { "Peak " .. format_total(row.peak), "muted" } } or {}
  end,
  body = ui.column{ gap = 1, daily_plot, notes },
}

local problem
local function show_usage(rows, why)
  grid.loading, problem = false, why
  if not rows then grid.empty = "Usage scan unavailable" return end
  grid.empty = "No supported agents found"
  grid.columns[allowance_index] = nil
  for _, row in ipairs(rows) do
    if row.lowest then
      grid.columns[allowance_index] = allowance_column
      break
    end
  end
  grid:set_items(rows)
end

local screen = ui.app{
  body = ui.column{ header, ui.column{ grid, spacer, details }, updated },
  focus = grid,
  footer_order = { "Ctrl+P", "Esc", "Ctrl+C", "Ctrl+R", "Enter" },
  hints = { { "↵", "Open agent details", short = "Open", action = "open" } },
  selection_value = function() return copy_usage(grid:current()) end,
  copy_label = "Copy agent usage",
  message = function() return problem and problem .. " · ⌃R to retry" end,
  on_layout = function(_, width, height)
    header.hidden = height < 6
    updated.hidden = height < 7
    grid.height = #grid.items > 0 and #grid.items + 1 or nil
    local row = grid:current()
    place_billing(row, width)
    local room = height - (header.hidden and 0 or 1) - (updated.hidden and 0 or 1) - (grid.height or height) - 1
    details.hidden = not row or room < 3 or width < 18
      or (row.history_pending and #row.windows == 0 and (row.quota_note == "" or updated.right ~= nil))
    spacer.hidden = details.hidden
    if details.hidden then return end

    details_lines = status_lines(row, width - 4)
    local content_height = room - 2
    daily_plot.height = row.daily and math.min(6, content_height) or 0
    if #details_lines > 0 and daily_plot.height >= 3 then
      daily_plot.height = math.min(daily_plot.height, math.max(2, content_height - #details_lines - 1))
    end
    daily_plot.hidden = daily_plot.height < 2
    local chart_height = daily_plot.hidden and 0 or daily_plot.height
    local gap = chart_height > 0 and #details_lines > 0 and content_height > chart_height + 1 and 1 or 0
    notes.height = math.min(#details_lines, content_height - chart_height - gap)
    notes.hidden = notes.height < 1 or (chart_height > 0 and gap == 0)
    details.height = 2 + chart_height + (notes.hidden and 0 or gap + notes.height)
  end,
}

local function open_agent(_, selected)
  local result, err = panes.open(ui.pane_title("📊 Usage", selected.label), { detail_agent = selected.id })
  if not result then screen:notify(err or "Cannot open agent details", "error") end
end

grid.on_open = open_agent
screen.on_details = open_agent

scan.attach(screen, show_usage)
screen:run{ id = "agent-usage", app = "rex-agent-usage" }
