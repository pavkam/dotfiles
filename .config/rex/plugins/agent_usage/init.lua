local M = {}

function M.setup(opts)
  local G = opts.ui.glyphs
  local status = { id = "agent-usage", app = "rex-agent-usage" }
  local pane = opts.sidebar.new{
    ui = opts.ui, viewer = opts.viewer, status = status,
    label = G.chart_bar + "Agent Usage", full_height = true, ratio = 0.65,
  }

  rex.action{
    name = "open_agent_usage",
    title = "Agent Usage",
    description = "Check usage and remaining allowance for local coding agents",
    keywords = "codex claude opencode cursor quota allowance subscription tokens dashboard",
    run = function(ctx)
      local source, blocks = opts.sidebar.source(ctx, "Focus a pane to open Agent Usage")
      local existing = pane.find(source, blocks)
      if existing then
        if source.block_id == existing then return { block_id = existing } end
        return pane.toggle(ctx, source, existing)
      end
      return pane.open(ctx, source)
    end,
  }
end

return M
