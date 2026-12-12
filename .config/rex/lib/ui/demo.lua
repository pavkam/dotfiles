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
  app:confirm("Clear the filter and restore the original job order?", function()
    grid.sorted = nil
    grid:filter("")
    grid:select(1)
    notice = "View reset"
    app.focus = grid
  end)
end
local controls = ui.column {
  grid,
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
  ui.rule(), themes, ui.rule(), description,
}
local files, err = ui.file_view { on_open = function(_, entry) notice = entry.path end }
local pages = { controls, palette, files or ui.label { text = err, style = "danger" } }
local tabs = ui.tabs {
  items = { "Jobs", "Colors", "Files" },
  on_change = function(_, item, index)
    for i, page in ipairs(pages) do
      page.hidden = i ~= index
    end
    notice = ({ "Click a heading to sort", "Select a role to see its style", "Type to filter · Enter to open" })[index]
    app.on_refresh = index == 3 and files and function() files:refresh() end or nil
    app.pulse_start = nil
  end,
}
pages[2].hidden, pages[3].hidden = true, true
local views = { grid, themes, files }
app = ui.app {
  search = function() return views[tabs.index] end,
  body = ui.column {
    ui.status { left = { { "REX  ", "focus" }, { "Component gallery", "title" } }, right = { { "Lua", "special" } } },
    tabs,
    controls,
    palette,
    pages[3],
    ui.status { left = function() return { { notice, "accent" } } end },
  },
  hints = {
    ui.keys_hint,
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
    { "Tab", "Focus the next control" },
    { "Shift+Tab", "Focus the previous control" },
    { "← →", "Switch tabs on the tab strip" },
    { "Enter", "Activate a button or toggle the checkbox", alias = "Space" },
    { section = "Views" },
    { "↑ ↓", "Select a row or scroll the text" },
    { "Enter", "Inspect a job, choose a color or expand a folder" },
    { "Ctrl+R", "Refresh files and preview the footer animation" },
    { "Click a heading", "Sort by that column or reverse its order" },
    { "F1", "Show or hide shortcuts" },
  },
}
app:run { id = "gallery", app = "rex-ui" }
