local M = {}
local terminal = "com.superlogical.terminal"

local function is_processes_pane(block_id)
  local status = rex.block.call(terminal, "program_status", { block_id = block_id })
  for _, report in ipairs(status and status.records or {}) do
    if report.id == "process-tree" and report.app == "rex-processes" then return true end
  end
  return false
end

function M.setup(opts)
  local viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua")
  local ui = opts.ui
  local open_by_tab = {}

  rex.action{
    name = "open_processes",
    title = "Toggle Processes",
    description = "Toggle a live process tree for the focused terminal",
    keywords = "process tree children descendants cpu memory rss tasks monitor terminate kill",
    run = function(ctx)
      local state, err = rex.session.list_blocks{}
      if not state then error(err, 0) end

      local source
      for _, block in ipairs(state.blocks or {}) do
        if block.block_id == ctx.block_id and block.placement == "placed" then
          source = block
          break
        end
      end
      if not source then error("Focus a terminal to open its process tree", 0) end

      local tab = source.window_id
      for _, block in ipairs(state.blocks) do
        if block.window_id == tab and block.placement == "placed" and block.creator_name == terminal then
          local id = block.block_id
          if id == open_by_tab[tab] or is_processes_pane(id) then
            local closed, close_err = rex.call("block.close", { session_id = ctx.session_id, block_id = id })
            if not closed then error(close_err, 0) end
            open_by_tab[tab] = nil
            return { closed = id }
          end
        end
      end
      if source.creator_name ~= terminal then error("Focus a terminal to open its process tree", 0) end

      local command = ui.command(viewer, { source_block = source.block_id }, ctx.server)

      local split, split_err = rex.session.new_split{
        anchor_id = source.block_id,
        direction = "horizontal",
        side = "after",
        ratio = 0.60,
        focus = true,
        layout = { block = {
          flavor = terminal .. ".shell",
          label = "Processes",
          options = { command = command },
        } },
      }
      if not split then error(split_err, 0) end
      open_by_tab[tab] = split.block_ids[1]
      return split
    end,
  }

  rex.bind(opts.key or "ctrl+space>p", "open_processes")
end

return M
