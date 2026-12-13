local M = {}

-- Toggle a live activity monitor beside the focused pane. The viewer runs on
-- the pane's host and reads that Mac's counters.
function M.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua"),
    status = { id = "activity", app = "rex-activity" },
    label = "Activity",
    ratio = opts.ratio or 0.62,
  }

  rex.action{
    name = "open_activity",
    title = "Toggle Activity",
    description = "Toggle a live monitor of CPU, memory, network, CPU cycles and processes",
    keywords = "activity monitor cpu memory network cycles ipc processes connections wall dashboard top",
    run = function(ctx)
      local source, blocks = sidebar.source(ctx, "Focus a pane to open Activity")
      local existing = pane.find(source, blocks)
      if existing then return pane.close(ctx, source, existing) end
      return pane.open(ctx, source, { interval = opts.interval, network = opts.network ~= false })
    end,
  }

  rex.bind(opts.key or "ctrl+space>a", "open_activity")
end

return M
