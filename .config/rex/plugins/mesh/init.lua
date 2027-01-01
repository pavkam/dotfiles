-- Mesh: the computers, channels and messages of the agents. Agents use the mesh command beside this file.
local M = {}

function M.setup(opts)
  local G = opts.ui.glyphs
  local pane = opts.sidebar.new{
    ui = opts.ui, viewer = opts.viewer, status = { id = "mesh", app = "rex-mesh" },
    label = G.spiderweb + "Mesh", full_height = true, ratio = 0.62,
  }

  rex.action{
    name = "open_mesh",
    title = "Toggle Mesh",
    description = "See the linked computers, their agents, the channels and the messages between agents",
    keywords = "mesh agents nodes computers hosts channels messages traffic mail network",
    run = function(ctx)
      local source, blocks = opts.sidebar.source(ctx, "Focus a pane to open Mesh")
      local existing = pane.find(source, blocks)
      if existing then return pane.toggle(ctx, source, existing) end
      return pane.open(ctx, source)
    end,
  }
  rex.bind(opts.key, "open_mesh")
end

return M
