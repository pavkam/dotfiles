local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = source:match("^(.*)/[^/]+$") or "."
local ui = dofile(root .. "/lib/ui.lua")
local sidebar = dofile(root .. "/lib/sidebar.lua")

local files = root .. "/plugins/files"
dofile(files .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  browser = files .. "/browser.lua",
  key = "ctrl+space>f",
}

local processes = root .. "/plugins/processes"
dofile(processes .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = processes .. "/viewer.lua",
  key = "ctrl+space>p",
}

local ports = root .. "/plugins/ports"
dofile(ports .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = ports .. "/viewer.lua",
  key = "ctrl+space>o",
}

-- Notes uses the Mac client's Copy action and the macOS pasteboard.
local pasteboard = io.open("/usr/bin/pbcopy", "r")
if pasteboard then
  pasteboard:close()
  local notes = root .. "/plugins/notes"
  dofile(notes .. "/init.lua").setup{
    ui = ui,
    sidebar = sidebar,
    viewer = notes .. "/viewer.lua",
    store = notes .. "/store.py",
    capture_key = "ctrl+space>enter",
    key = "ctrl+space>n",
  }
end

local activity = root .. "/plugins/activity"
dofile(activity .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = activity .. "/viewer.lua",
  key = "ctrl+space>a",
}

local browser = root .. "/plugins/browser"
dofile(browser .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  root = browser,
  key = "ctrl+space>b",
  url_key = "ctrl+space>u",
}

local tasks = root .. "/plugins/tasks"
dofile(tasks .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  root = tasks,
  key = "ctrl+space>t",
}
