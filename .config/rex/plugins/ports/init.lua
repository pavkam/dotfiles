local M = {}

function M.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua"),
    status = { id = "ports-view", app = "rex-ports" },
    label = "🔌 Ports",
    ratio = 0.58,
  }

  rex.action{
    name = "open_ports",
    title = "Toggle Ports",
    description = "Toggle the live port and mapping view for this tab",
    keywords = "network listening port tcp udp forward map tunnel",
    run = function(ctx)
      local source, blocks = sidebar.source(ctx, "Focus a pane to toggle Ports")
      local existing = pane.find(source, blocks)
      if existing then return pane.close(ctx, source, existing) end
      return pane.open(ctx, source, { icons = opts.icons ~= false })
    end,
  }

  rex.bind(opts.key or "ctrl+space>o", "open_ports")
end

return M
