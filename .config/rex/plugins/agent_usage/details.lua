-- A read-only report. The parent owns the agent selection, this pane owns its scan.
local ui, usage = ...
local G = ui.glyphs -- every symbol comes from the toolkit's table, never as a character in a string
local format = usage.format
local page

local function exact(value)
  return (("%.0f"):format(value):reverse():gsub("(%d%d%d)", "%1,"):reverse():gsub("^,", ""))
end

local function inspect(row, label, value)
  local text = label .. "  " .. exact(value)
  if ui.width(text .. row.unit) + 7 <= page.width then text = text .. " " .. row.unit end
  page:notify(text)
end

local function stats(values)
  local total, active, peak = 0, 0, 1
  for i, value in ipairs(values) do
    total = total + value
    if value > 0 then active = active + 1 end
    if value > values[peak] then peak = i end
  end
  return total, active, peak
end

local function cumulative(values)
  local series = { 0 }
  for i, value in ipairs(values) do series[i + 1] = series[i] + value end
  return series, series[#series]
end

local function daily_card(row, width)
  local values, dates = row.totals.history, row.history_dates
  local total, active, peak = stats(values)
  local peak_label = ("Peak " .. format(values[peak])) + G.sep + os.date("%b %d", dates[peak])
  local average = format(total / #values) .. "/day"
  local active_label = active .. (active == 1 and " active day" or " active days")
  local caption = { { peak_label, "title" } }
  local right = width >= 41 and active_label or average
  if ui.width(peak_label .. right) + 6 > width then right = "" end
  if width >= ui.width(peak_label .. average .. active_label) + 10 then
    caption[#caption + 1] = { "  " .. G.sep .. "  " .. average, "muted" }
  end
  return ui.card{
    title = (width >= 35 and "Last " or "") .. #values .. " days",
    right = { { format(total) .. " " .. row.unit, row.style } },
    body = ui.column{
      ui.plot{ stretch = true, series = { { values = values, style = row.style, fill = true } },
        on_sample = function(i) inspect(row, os.date("%b %d", dates[i]), values[i]) end },
      ui.rows(function(w)
        return { ui.chart_axis(w, #values, function(i)
          if i == #values then return "Today", "title" end
          if i == 1 or (w >= 42 and (i - 1) % 7 == 0 and i <= #values - 5)
            or (w < 42 and w >= 24 and i == 15) then
            return os.date("%b %d", dates[i])
          end
        end) }
      end, { height = 1 }),
      ui.status{ left = caption, right = { { right, "muted" } } },
    },
  }
end

local function hour_card(row)
  local hourly = row.totals.hourly
  local _, _, peak = stats(hourly)
  local time = ("%02d:00"):format(peak - 1)
  return ui.card{
    title = "By hour", right = { { "30 days", "muted" } },
    body = ui.column{
      ui.bar_chart{
        values = hourly,
        on_sample = function(i) inspect(row, ("%02d:00"):format(i - 1), hourly[i]) end,
        style = function(i) return i == peak and "yellow" or "series_1" end,
        labels = function(i, w)
          if (i - 1) % 6 == 0 or i == 24 then
            return ("%02d"):format(i - 1) .. (w >= 38 and ":00" or "")
          end
        end,
      },
      ui.status{ left = { { "Peak ", "muted" }, { time, "yellow" }, { "  " .. G.sep .. "  " .. format(hourly[peak]) .. " " .. row.unit, "text" } } },
    },
  }
end

local function week_card(row, width)
  local current, now = cumulative(row.daily)
  local previous, before = cumulative(row.totals.previous_week)
  local change = before > 0 and ("%+.1f%%"):format((now - before) / before * 100) or nil
  local legend = ui.legend({ { (width < 35 and "7d " or "Last 7d ") .. format(now), "cyan" },
    { "Prior " .. format(before), "magenta" } })
  local comparison = ui.plot{
    stretch = true, series = { { values = previous, style = "magenta" }, { values = current, style = "cyan" } },
    on_sample = function(i)
      local day = math.max(2, i)
      local label = os.date("%b %d", row.dates[day - 1])
      local full = label .. "  " .. exact(current[day]) .. " vs " .. exact(previous[day])
      page:notify(ui.width(full) + 6 <= page.width and full
        or label .. "  " .. format(current[day]) .. " vs " .. format(previous[day]))
    end,
  }
  if before + now == 0 then
    comparison = ui.label{ text = "No usage in the last 14 days", style = "muted" }
  end
  return ui.card{
    title = "7-day pace", right = { { change, "title" } },
    body = ui.column{
      comparison,
      ui.status{ left = legend },
      ui.status{ left = { { "Cumulative through " .. ui.local_time(row.checked_at, "%H:%M"), "muted" } } },
    },
  }
end

local function add_note(rows, width, text, style)
  if not text or text == "" then return end
  for _, line in ipairs(ui.wrap_words(text, width)) do
    rows[#rows + 1] = ui.label{ text = line, style = style or "muted" }
  end
end

local function totals(row, width)
  if type(row) ~= "table" or not row.daily then return {} end
  local a, b, c = format(row.today), format(row.week), format(row.month)
  local month = os.date("%b", row.checked_at)
  local spans
  for _, labels in ipairs({
    { "Today ", "  " .. G.sep .. "  7 days ", "  " .. G.sep .. "  Month " },
    { "Today ", "  7d ", "  " .. month .. " " },
    { "1d ", " 7d ", " " .. month .. " " },
  }) do
    spans = { { labels[1], "muted" }, { a, "title" }, { labels[2], "muted" },
      { b, "title" }, { labels[3], "muted" }, { c, "title" } }
    if ui.measure(spans) <= width then break end
  end
  local icon = ui.padded_icon(row.icon)
  if ui.measure(spans) + ui.width(icon) <= width then table.insert(spans, 1, { icon, row.style }) end
  if ui.measure(spans) + ui.width(row.unit) + 1 <= width then
    spans[#spans + 1] = { " " .. row.unit, "muted" }
  end
  return spans
end

local function notes(rows, row, width)
  add_note(rows, width, row.history_kept, "warning")
  add_note(rows, width, row.allowance_kept, "warning")
  add_note(rows, width, row.history_note, "warning")
  if #row.windows == 0 and not usage.updated.right then
    for _, line in ipairs(usage.billing_lines(row, width)) do rows[#rows + 1] = ui.label{ spans = line } end
  end
  if row.id == "cursor" and not row.history_pending and not row.daily then
    add_note(rows, width, "Save a Cursor usage export to ~/.config/rex/cursor-usage.csv and press Ctrl+R.")
  end
end

local function allowance(rows, row, width)
  if #row.windows == 0 then return end
  local gauges = usage.allowance_lines(row, math.max(1, width - 4))
  rows[#rows + 1] = ui.stats_card("Allowance", function() return gauges end, #gauges + 2)
end

-- The report is as tall as its cards need. The view around it scrolls.
local function sized(rows)
  rows.height = 0
  for _, row in ipairs(rows) do rows.height = rows.height + row.height end
  return rows
end

local function report(row, width, height)
  local rows = ui.column{}
  if type(row) ~= "table" then return sized(rows) end
  notes(rows, row, width)
  allowance(rows, row, width)
  if not row.daily then return sized(rows) end
  if stats(row.totals.history) == 0 then
    add_note(rows, width, "No usage recorded in the last 30 days.")
    return sized(rows)
  end

  local wide = width >= 75
  local available = height - sized(rows).height
  local count = wide and 2 or 3
  local size = math.max(6, math.min(13, math.floor(available / count)))
  local daily = daily_card(row, width)
  daily.height = math.max(6, math.min(16, available - size * (count - 1)))
  local week, hours = week_card(row, wide and math.floor((width - 1) / 2) or width), hour_card(row)
  rows[#rows + 1] = daily
  if wide then rows[#rows + 1] = ui.row{ gap = 1, height = size, week, hours }
  else
    week.height, hours.height = size, size
    rows[#rows + 1], rows[#rows + 2] = week, hours
  end
  return sized(rows)
end

local charts = ui.text_view{ text = "", render = report, scrollbar = true }
usage.header.left = function(width) return totals(charts.text, width) end
local function copy_report()
  local row = charts.text
  if type(row) ~= "table" then return nil, "No usage data" end
  local summary, err = usage.copy(row)
  if not summary then return nil, err end
  local lines = { summary }
  if row.daily then
    lines[#lines + 1] = "Daily " .. row.unit
    for i, value in ipairs(row.totals.history) do
      lines[#lines + 1] = ("%s\t%.0f"):format(os.date("%Y-%m-%d", row.history_dates[i]), value)
    end
    lines[#lines + 1] = "Hourly " .. row.unit .. " over 30 days"
    for i, value in ipairs(row.totals.hourly) do lines[#lines + 1] = ("%02d:00\t%.0f"):format(i - 1, value) end
  end
  return table.concat(lines, "\n")
end

page = ui.app{
  body = ui.column{ ui.section_header(usage.header), charts, usage.updated }, focus = charts,
  footer_order = ui.action_order{ open = false },
  selection_value = copy_report, copy_label = "Copy exact usage and history",
  shortcuts = {
    { section = "Charts" },
    { "Click", "Read a day, hour or running total" },
    { "PgUp PgDn", "Scroll the charts" },
  },
  on_layout = function(_, width, height)
    usage.header.hidden, usage.updated.hidden = height < 4, height < 5
    usage.place_billing(type(charts.text) == "table" and charts.text, width)
  end,
}
usage.scan.attach(page, function(rows)
  charts.text = rows[1]
end, usage.id)
return page:run{ id = "agent-usage-detail", app = "rex-agent-usage" }
