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
  log_key = "ctrl+space>g",
}

-- Notes follows the Tasks master when one is known.
local notes = root .. "/plugins/notes"
dofile(notes .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = notes .. "/viewer.lua",
  capture_key = "ctrl+space>enter",
  key = "ctrl+space>n",
}

local activity = root .. "/plugins/activity"
dofile(activity .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = activity .. "/viewer.lua",
  key = "ctrl+space>a",
}

local agent_usage = root .. "/plugins/agent_usage"
dofile(agent_usage .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = agent_usage .. "/viewer.lua",
}

local tmux = root .. "/plugins/tmux"
dofile(tmux .. "/init.lua").setup{
  ui = ui,
  root = tmux,
}

local browser = root .. "/plugins/browser"
dofile(browser .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  root = browser,
  key = "ctrl+space>b",
  url_key = "ctrl+space>u",
}

local mac_apps = root .. "/plugins/mac_apps"
dofile(mac_apps .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  viewer = mac_apps .. "/viewer.lua",
  key = "ctrl+space>m",
}

local tasks = root .. "/plugins/tasks"
dofile(tasks .. "/init.lua").setup{
  ui = ui,
  sidebar = sidebar,
  root = tasks,
  key = "ctrl+space>t",
}
