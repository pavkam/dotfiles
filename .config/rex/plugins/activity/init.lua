local M = {}

function M.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua"),
    status = { id = "activity", app = "rex-activity" },
    label = "Activity",
    ratio = opts.ratio or 0.62,
  }

  local function toggle(ctx)
    local source, blocks = sidebar.source(ctx, "Focus a pane to open Activity")
    local existing = pane.find(source, blocks)
    if existing then return pane.close(ctx, source, existing) end
    local args = { source_block = source.block_id, icons = opts.icons ~= false,
      interval = opts.interval, network = opts.network ~= false }
    if ctx.server then
      args.activity_modules = {}
      for _, name in ipairs({ "processes", "ports" }) do
        local file = assert(io.open(opts.viewer:gsub("viewer%.lua$", name .. ".lua"), "r"))
        args.activity_modules[name] = file:read("*a")
        file:close()
      end
    end
    return pane.open(ctx, source, args)
  end

  rex.action{
    name = "open_activity",
    title = "Toggle Activity",
    description = "Inspect the terminal’s process tree or all your processes and manage port forwards; on macOS also monitor CPU, memory and network",
    keywords = "activity monitor cpu memory network cycles ports forwarding ipc processes connections wall dashboard top",
    run = toggle,
  }
  rex.bind(opts.key or "ctrl+space>a", "open_activity")
end

return M
