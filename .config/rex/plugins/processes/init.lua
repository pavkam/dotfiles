local M = {}

function M.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua"),
    status = { id = "process-tree", app = "rex-processes" },
    label = "Processes",
    ratio = 0.60,
  }

  rex.action{
    name = "open_processes",
    title = "Toggle Processes",
    description = "Toggle a live process tree for the focused terminal",
    keywords = "process tree children descendants cpu memory rss tasks monitor terminate kill",
    run = function(ctx)
      local source, blocks = sidebar.source(ctx, "Focus a terminal to open its process tree")
      local existing = pane.find(source, blocks)
      if existing then return pane.close(ctx, source, existing) end
      if not sidebar.is_terminal(source) then error("Focus a terminal to open its process tree", 0) end
      return pane.open(ctx, source, { source_block = source.block_id, icons = opts.icons ~= false })
    end,
  }

  rex.bind(opts.key or "ctrl+space>p", "open_processes")
end

return M
