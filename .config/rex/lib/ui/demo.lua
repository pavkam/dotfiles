-- Launch from a Rex terminal with rex do ~/.config/rex/lib/ui/demo.lua
local source = debug.getinfo(1, "S").source:gsub("^@", "")
local ui = ui or dofile(rex.args.ui_path or source:match("^(.*)/ui/demo.lua$") .. "/ui.lua")
local app
local notice = "Select a job to inspect it"
local jobs = {
  { name = "Compile", stage = "Build", state = "Passed", seconds = 18 },
  { name = "Lint", stage = "Check", state = "Passed", seconds = 2 },
  { name = "Unit tests", stage = "Check", state = "Running", seconds = 37 },
  { name = "Integration", stage = "Check", state = "Queued", seconds = 0 },
  { name = "Package", stage = "Release", state = "Queued", seconds = 0 },
}
local colors = { Passed = "success", Running = "accent", Queued = "warning" }
local function inspect(_, job) notice = job.name .. " · " .. job.state .. " · " .. job.seconds .. "s" end
local grid = ui.table {
  items = jobs,
  id_of = function(job) return job.name end,
  on_open = inspect,
  columns = {
    { title = "Job", key = "name", min = 10, weight = 2 },
    { title = "State", key = "state", width = 8, style = function(job) return colors[job.state] end },
    { title = "Time", key = "seconds", width = 6, align = "right", format = function(s) return s .. "s" end },
    { title = "Stage", key = "stage", min = 8, style = "special" },
  },
}
local function reset()
  app:confirm({ "Reset the job view?", "Clears the filter and restores the original order." }, function()
    grid.sorted = nil
    grid:filter("")
    grid:select(1)
    notice = "View reset"
    app.focus = grid
  end, { verb = "Reset" })
end
local load = { 3, 5, 4, 8, 12, 9, 15, 22, 18, 30, 26, 41, 38, 52, 47, 63, 58, 71, 66, 84, 78, 92, 70, 55 }
local controls = ui.column {
  grid,
  ui.section { title = "Meters and sparklines" },
  ui.gauge { height = 1, label = "Build", label_width = 7, value = 0.62, done = "success" },
  ui.gauge { height = 1, label = "CPU", label_width = 7, value = 0.83, ramp = true },
  ui.gauge { height = 1, label = "Done", label_width = 7, value = 1, done = "success", detail = "7/7" },
  ui.status { left = function()
    local spans = { { "Load    ", "muted" } }
    for _, s in ipairs(ui.spark_spans(load, 24, { ceiling = 100, ramp = true })) do spans[#spans + 1] = s end
    spans[#spans + 1] = "  "
    for _, s in ipairs(ui.braille_spark(load, 12, { ceiling = 100, ramp = true })) do spans[#spans + 1] = s end
    return spans
  end },
  ui.row {
    height = 1, gap = 1,
    ui.button { width = 10, label = "Reset", on_press = reset },
    ui.checkbox {
      width = 16, label = "Bold rows",
      on_change = function(_, enabled) grid.row_bold = enabled end,
    },
    ui.progress { value = 0.4 },
  },
}
local slots = {}
for name, index in pairs(ui.palette) do slots[index] = name end
local function swatches(label, first)
  local spans = { { label, "title" } }
  for i = first, first + 7 do
    spans[#spans + 1] = { "██ ", slots[i] }
  end
  return ui.status { left = spans }
end
-- Data ramps, surfaces and the colour tier. Cycle the tier to compare 16, 256 and truecolor.
local function ramp(label, prefix, count)
  local spans = { { label, "title" } }
  for i = 1, count do spans[#spans + 1] = { "██ ", prefix .. i } end
  return ui.status { left = spans }
end
local depths = { 16, 256, 24 }
local function depth_label() return "Tier " .. (ui.color_depth() == 24 and "truecolor" or ui.color_depth()) end
local depth_button = ui.button {
  width = 18, label = depth_label,
  on_press = function()
    local now = ui.color_depth()
    local next_depth = depths[1]
    for i, d in ipairs(depths) do if d == now then next_depth = depths[i % #depths + 1] end end
    ui.set_color_depth(next_depth)
  end,
}
local surfaces = ui.status { left = function()
  return { { "  Raised  ", "title" }, { " Card ", "raised", opaque = true }, "  ",
    { "Inactive", "selection_inactive" }, "  ", { "Border ─", "border" }, "  ", { "Faint", "faint" },
    "  ", { "Key", "key" } }
end }
local themes = ui.list {
  items = {
    { icon = "●", label = "Accent", icon_style = "accent", detail = "Navigation" },
    { icon = "◎", label = "Focus", icon_style = "focus", detail = "Active control" },
    { icon = "◆", label = "Info", icon_style = "info", detail = "Details" },
    { icon = "✓", label = "Success", icon_style = "success", detail = "Completed" },
    { icon = "▲", label = "Warning", icon_style = "warning", detail = "Attention" },
    { icon = "×", label = "Danger", icon_style = "danger", detail = "Failure" },
    { icon = "✦", label = "Special", icon_style = "special", detail = "Shortcuts" },
    { icon = "●", label = "Bright", icon_style = "bright", detail = "Emphasis" },
    { icon = "○", label = "Muted", icon_style = "muted", detail = "Secondary text" },
    { icon = "·", label = "Faint", icon_style = "faint", detail = "Tertiary text" },
    { icon = "⌃P", label = "Key", icon_style = "key", detail = "Footer and action keys" },
    { icon = "─", label = "Border", icon_style = "border", detail = "Card and panel edges" },
    { icon = "─", label = "Border focus", icon_style = "border_focus", detail = "Focused panel edge" },
    { icon = "▇", label = "Chart 1–4", icon_style = "chart_3", detail = "Sequential load ramp" },
    { icon = "■", label = "Series 1–6", icon_style = "series_2", detail = "Categorical data" },
  },
  on_open = function(_, item) notice = item.label .. " · " .. item.detail end,
}
local description = ui.text_view {
  height = 3,
  style = "muted",
  focus_style = "accent",
  text = function()
    if not themes:current() then return "" end
    local name = themes:current().icon_style
    return "Use the "
      .. name
      .. ' role on a label or a span.\nui.label{ text = "Example", style = "'
      .. name
      .. '" }'
  end,
}
local palette = ui.column {
  swatches("  Normal  ", 0),
  swatches("  Bright  ", 8),
  ramp("  Ramp    ", "chart_", 4),
  ramp("  Series  ", "series_", 6),
  surfaces,
  ui.row { height = 1, gap = 1, ui.label { width = 10, text = "" }, depth_button },
  ui.rule(), themes, ui.rule(), description,
}
local files, err = ui.file_view { on_open = function(_, entry) notice = entry.path end }
-- Motion: draw the settled state, and let the overlay animate cells on replay.
local easings = { "linear", "out_cubic", "in_out_cubic", "out_back", "out_expo" }
local replay_start, counter_spring, counter_target = nil, ui.spring(0, 0.12, 0.002), 0
local spinner_kinds = { "braille", "dots", "line" }
local function motion_lines(w, h, now)
  local lines = {}
  local t = replay_start and (now - replay_start) / ui.motion.glow or 1
  lines[1] = ui.line(w, { { "Easing", "title" }, { "  ↵ replays · ui.motion.glow = " .. ui.motion.glow .. " s", "muted" } })
  local track = math.max(4, w - 16)
  for i, name in ipairs(easings) do
    local pos = math.max(0, math.min(track - 1, math.floor(ui.ease[name](t) * (track - 1) + 0.5)))
    lines[i + 1] = ui.line(w, { { ("  %-13s"):format(name), "muted" },
      { string.rep("─", pos), "border" }, { "●", "focus" }, { string.rep("─", track - pos - 1), "border" } })
  end
  lines[7] = ""
  local spin = { { "Spinners", "title" }, "  " }
  for _, kind in ipairs(spinner_kinds) do
    local glyph = replay_start and ui.spinner(kind):frame(now) or ui.spinner(kind).frames[1]
    spin[#spin + 1] = { glyph, "accent" }
    spin[#spin + 1] = { " " .. kind .. "   ", "muted" }
  end
  lines[8] = ui.line(w, spin)
  lines[9] = ui.line(w, { { "Counter ", "title" }, { ("  %6d"):format(math.floor(counter_spring:value(now) + 0.5)), "bright" },
    { "  spring, half-life 0.12 s", "muted" } })
  local swatch = "Ramp      "
  for _, code in ipairs(ui.ramp()) do swatch = swatch .. ui.paint(code, "━━━") .. " " end
  for _, code in ipairs(ui.ramp({ "focus", "accent", "info", "muted" }, 8)) do swatch = swatch .. ui.paint(code, "━") end
  lines[10] = swatch .. string.rep(" ", math.max(0, w - 10 - 5 * 4 - 8))
  lines[11] = ui.line(w, { { "Motion  ", "title" }, { ui.motion_enabled() and "  on" or "  off (REX_UI_MOTION=off)", "muted" } })
  for i = 1, h do lines[i] = lines[i] or "" end
  return lines
end
local motion_page = ui.widget({ focusable = true, hidden = true }, {
  draw = function(_, w, h) return motion_lines(w, h, os.clock()) end,
  overlay = function(_, lines, now, box)
    local fresh = motion_lines(box.w, box.h, now)
    for i = 1, box.h do lines[i] = fresh[i] end
    if replay_start and now - replay_start > ui.motion.glow + 0.6 then replay_start = nil end
    return replay_start ~= nil or not counter_spring:settled(now)
  end,
  handle = function(_, key)
    if key ~= "open" then return false end
    replay_start = os.clock()
    counter_target = counter_target + 1000 + math.floor(os.clock() * 7919) % 9000
    counter_spring:set(counter_target, replay_start)
    notice = "Replaying easing, spinners and counter"
    return true
  end,
})
-- Master-detail: side by side from the l breakpoint (120 columns), below it under the list.
local split_list = ui.list {
  items = jobs, id_of = function(job) return job.name end,
  format = function(job) return { label = job.name, icon = "●", icon_style = colors[job.state], detail = job.state } end,
}
local split_job, split_page
local split_detail = ui.text_view { text = function()
  local job = split_job
  if not job then return "" end
  return {
    { job.name, "title" }, { job.stage .. " · " .. job.state .. " · " .. job.seconds .. "s", colors[job.state] }, "",
    { "Layout: " .. (split_page.mode or "") .. ". Panes sit side by side from 120 columns and stack below that.", "muted" },
    { "Tab moves between the list and this pane. The detail waits 120 ms while the selection moves.", "muted" },
  }
end }
local details = ui.details_toggle(ui.preferences("gallery"))
split_page = ui.split {
  toggle = details,
  master = split_list, detail = split_detail, hidden = true,
  on_select = function(_, job) split_job = job end,
}
local pages = { controls, palette, files or ui.label { text = err, style = "danger" }, motion_page, split_page }
local tabs = ui.tabs {
  items = { "Jobs", "Colors", "Files", "Motion", "Split" },
  on_change = function(_, item, index)
    for i, page in ipairs(pages) do
      page.hidden = i ~= index
    end
    notice = ({ "Click a heading to sort", "Select a role to see its style", "Type to filter · Enter to open",
      "Press Enter to replay the motion samples", "F1 toggles Details · Resize to adapt" })[index]
    app.on_refresh = index == 3 and files and function() files:refresh() end or nil
    app.pulse_start = nil
  end,
}
pages[2].hidden, pages[3].hidden = true, true
local views = { grid, themes, files, nil, split_list }
app = ui.app {
  search = function() return views[tabs.index] end,
  keys = { F1 = "toggle_details" },
  option_strip = ui.option_strip(function() return tabs.index == 5 and { details } or {} end),
  body = ui.column {
    ui.status { left = { { "REX  ", "focus" }, { "Component gallery", "title" } }, right = { { "Lua", "special" } } },
    tabs,
    controls,
    palette,
    pages[3],
    motion_page,
    split_page,
    ui.status { left = function() return { { notice, "accent" } } end },
  },
  hints = {
    { "Tab", "Focus", "accent" },
    { "←→", "Choose", "special" },
    { "↵", "Select", "success" },
    ui.close_hint,
  },
  counter = function()
    local view = views[tabs.index]
    return view and view:counter()
  end,
  message = function() return tabs.index == 3 and files and files.message or nil end,
  shortcuts = ui.edit_shortcuts {
    title = "Gallery",
    { section = "Controls" },
    { "Tab", "Focus the next control", short = "Next control" },
    { "Shift+Tab", "Focus the previous control", short = "Previous control" },
    { "← →", "Switch tabs on the tab strip", short = "Switch tabs" },
    { "Enter", "Activate a button or toggle the checkbox", short = "Activate control", alias = "Space" },
    { section = "Views" },
    { "↑ ↓", "Select a row or scroll the text", short = "Select / scroll" },
    { "Enter", "Inspect a job, choose a color or expand a folder", short = "Open item" },
    { "Ctrl+R", "Refresh files and preview the footer animation", short = "Refresh files" },
    { "Click a heading", "Sort by that column or reverse its order", short = "Sort / reverse" },
  },
}
app:run { id = "gallery", app = "rex-ui" }
