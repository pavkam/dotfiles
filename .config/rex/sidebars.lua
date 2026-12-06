local source = debug.getinfo(1, "S").source:gsub("^@", "")
local root = source:match("^(.*)/[^/]+$") or "."
local ui = dofile(root .. "/lib/ui.lua")

local files = root .. "/plugins/files"
dofile(files .. "/init.lua").setup{
  ui = ui,
  browser = files .. "/browser.lua",
  key = "ctrl+space>f",
}

local processes = root .. "/plugins/processes"
dofile(processes .. "/init.lua").setup{
  ui = ui,
  viewer = processes .. "/viewer.lua",
  key = "ctrl+space>p",
}

local ports = root .. "/plugins/ports"
dofile(ports .. "/init.lua").setup{
  ui = ui,
  viewer = ports .. "/viewer.lua",
  key = "ctrl+space>o",
}
