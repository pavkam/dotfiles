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
local field = ui.field {
  prefix = "⌕ ",
  placeholder = "Filter jobs",
  on_change = function(_, value) grid:filter(value) end,
  on_submit = function() app.focus = grid end,
}
local function reset()
  app:confirm("Clear the filter and restore the original job order?", function()
    field:set("")
    grid.sorted = nil
    grid:filter("")
    grid:select(1)
    notice = "View reset"
    app.focus = grid
  end)
end
local function recolor(_, enabled)
  ui.set_theme(enabled and {
    accent = "#55cfea",
    focus = { fg = "#b4eaff", bold = true },
    active = { fg = 117, bold = true, underline = true },
    selection = { bg = "#22455c" },
    selected = { fg = "#ffffff", bold = true },
    button = { bg = 117, fg = 16, bold = true },
    success = "#77dc9d",
    special = "#d9a6ff",
    warning = "#ffc26e",
  } or nil)
end
local controls = ui.column {
  ui.row { height = 1, gap = 1, field, ui.button { width = 10, label = "Reset", on_press = reset } },
  ui.rule(),
  grid,
  ui.row { height = 1, gap = 1, ui.checkbox { width = 14, label = "Truecolor", on_change = recolor }, ui.progress {
    value = 0.4,
  } },
}
local themes = ui.list {
  items = {
    { icon = "●", label = "Accent", icon_style = "accent", detail = "Navigation" },
    { icon = "✓", label = "Success", icon_style = "success", detail = "Completed" },
    { icon = "▲", label = "Warning", icon_style = "warning", detail = "Attention" },
    { icon = "×", label = "Danger", icon_style = "danger", detail = "Failure" },
    { icon = "◆", label = "Special", icon_style = "special", detail = "Shortcuts" },
  },
  on_open = function(_, item) notice = item.label .. " · " .. item.detail end,
}
local description = ui.text_view {
  height = 3,
  style = "muted",
  focus_style = "accent",
  text = function()
    local name = themes:current().icon_style
    return "Use the "
      .. name
      .. ' role on a label or a span.\nui.label{ text = "Example", style = "'
      .. name
      .. '" }'
  end,
}
local palette = ui.column { themes, ui.rule(), description }
local files, err = ui.file_view { on_open = function(_, entry) notice = entry.path end }
local pages = { controls, palette, files or ui.label { text = err, style = "danger" } }
local tabs = ui.selector {
  items = { "Jobs", "Colors", "Files" },
  on_change = function(_, item, index)
    for i, page in ipairs(pages) do
      page.hidden = i ~= index
    end
    notice = ({ "Click a heading to sort", "Select a role to see its style", "Type to filter · Enter to open" })[index]
  end,
}
pages[2].hidden, pages[3].hidden = true, true
local views = { grid, themes, files }
app = ui.app {
  bracketed_paste = true,
  body = ui.column {
    ui.status { left = { { "REX  ", "focus" }, { "Component gallery", "title" } }, right = { { "Lua", "special" } } },
    tabs,
    ui.rule(),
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
    { "Type", "Filter jobs or files" },
    { "Ctrl+U", "Clear the filter" },
    { "Click a heading", "Sort by that column or reverse its order" },
    { "s", "Sort by the next column" },
    { "S", "Reverse the sort order" },
    { "F1", "Show or hide shortcuts" },
  },
}
app:run { id = "gallery", app = "rex-ui" }
