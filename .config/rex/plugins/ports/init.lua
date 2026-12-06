local M = {}
local terminal = "com.superlogical.terminal"

local function is_ports_pane(block_id)
  local status = rex.block.call(terminal, "program_status", { block_id = block_id })
  for _, record in ipairs(status and status.records or {}) do
    if record.id == "ports-view" and record.app == "rex-ports" then return true end
  end
  return false
end

function M.setup(opts)
  local viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua")
  local ui = opts.ui
  local open_by_tab = {}

  rex.action{
    name = "open_ports",
    title = "Toggle Ports",
    description = "Toggle the live port and mapping view for this tab",
    keywords = "network listening port tcp udp forward map tunnel",
    run = function(ctx)
      local state, err = rex.session.list_blocks{}
      if not state then error(err, 0) end
      local tab
      for _, block in ipairs(state.blocks or {}) do
        if block.block_id == ctx.block_id and block.placement == "placed" then
          tab = block.window_id
          break
        end
      end
      if not tab then error("Focus a pane to toggle Ports", 0) end

      for _, block in ipairs(state.blocks) do
        if block.window_id == tab and block.placement == "placed" and block.creator_name == terminal then
          local id = block.block_id
          if id == open_by_tab[tab] or is_ports_pane(id) then
            local closed, close_err = rex.call("block.close", { session_id = ctx.session_id, block_id = id })
            if not closed then error(close_err, 0) end
            open_by_tab[tab] = nil
            return { closed = id }
          end
        end
      end

      local command = ui.command(viewer, { icons = opts.icons ~= false }, ctx.server)

      local split, split_err = rex.session.new_split{
        anchor_id = ctx.block_id,
        direction = "horizontal",
        side = "after",
        ratio = 0.58,
        focus = true,
        layout = { block = {
          flavor = terminal .. ".shell",
          label = "🔌 Ports",
          options = { command = command },
        } },
      }
      if not split then error(split_err, 0) end
      open_by_tab[tab] = split.block_ids[1]
      return split
    end,
  }

  rex.bind(opts.key or "ctrl+space>o", "open_ports")
end

return M
