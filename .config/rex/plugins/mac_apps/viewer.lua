local ui = ui or dofile(rex.args.ui_path)
local root = ui.plugin_dir()
local picker = assert(loadfile(root .. "picker.lua"))(ui)
local live = assert(loadfile(root .. "live.lua"))(ui)
local status = { id = "mac-apps", app = "rex-mac-apps" }
local adapter = root .. "adapter"
if ui.remote then
  -- A bundled Lua viewer uses the native adapter installed on the Mac that owns this pane.
  local config = (os.getenv("REX_CONFIG") or ""):match("^(.*)/[^/]+$")
    or (os.getenv("XDG_CONFIG_HOME") or os.getenv("HOME") .. "/.config") .. "/rex"
  adapter = config .. "/plugins/mac_apps/adapter"
end
local recent, target, current, previous, note = {}
while true do
  if not target then
    local app = picker.new(rex, adapter, recent, note)
    app:refresh("initial")
    app:run(status)
    target = app.chosen
    if not target then break end
  end
  if target.uid ~= recent[1] then
    recent[2], recent[1] = recent[1], target.uid
    previous = current
  end
  current = target
  local page
  page, note = live.run(rex, adapter, status, target, previous)
  if page and page.dismiss then break end
  if page and page.access then
    rex.exec({ adapter, "control" }, { timeout = 15 })
    note = "Allow Accessibility, then refresh"
  end
  target = page and page.next
end
