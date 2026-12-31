-- Shared fixtures for the Tasks busted specs: where the plugin lives, and its
-- viewer without a terminal. The store itself is the Python backend, tested in
-- backend/tests.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/support/")
local tasks = { root = root, plugin = root .. "/plugins/tasks" }

-- Runs viewer.lua against a fake Rex host and returns its page, not yet drawn.
function tasks.launch(ui, host, args)
  local page
  host.args = args
  local facade = setmetatable({}, { __index = ui })
  function facade.preferences() return ui.preferences("tasks", false) end
  function facade.plugin_dir() return tasks.plugin .. "/" end
  function facade.app(opts)
    opts.host = host
    page = ui.app(opts)
    function page.run(self, _, active)
      page = active and active() or self
      return page
    end
    return page
  end
  local source = assert(io.open(tasks.plugin .. "/viewer.lua"))
  local code = source:read("*a")
  source:close()
  assert((loadstring or load)("local ui, rex = ...\n" .. code, "@tasks/viewer.lua"))(facade, host)
  return page
end

return tasks
