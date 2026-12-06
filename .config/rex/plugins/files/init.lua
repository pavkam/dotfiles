local M = {}
local terminal = "com.superlogical.terminal"
local label = "📁 Files"

local function is_files_pane(block_id)
  if not block_id then return false end
  local status = rex.block.call(terminal, "program_status", { block_id = block_id })
  for _, report in ipairs(status and status.records or {}) do
    if report.id == "files-view" and report.app == "rex-files" then return true end
  end
  return false
end

local page_keys = {
  up = { data = "\27[5~", fallback = "client.prompt.previous" },
  down = { data = "\27[6~", fallback = "client.prompt.next" },
}

local function send_navigation(ctx, key)
  if is_files_pane(ctx.block_id) then
    local written, err = rex.block.call(terminal, "write", { block_id = ctx.block_id, data = key.data })
    if not written then error(err, 0) end
  elseif ctx.client_id then
    rex.client.queue(key.fallback, key.args)
  end
end

function M.setup(opts)
  local browser = assert(opts.browser, "Pass the absolute path to browser.lua")
  local ui = opts.ui
  local open_by_tab = {}

  rex.action{
    name = "open_files",
    title = "Toggle Files",
    description = "Toggle a file tree for this tab",
    keywords = "open close browse directory file tree explorer",
    run = function(ctx)
      if not ctx.block_id then error("Focus a terminal to open its files", 0) end
      local state, state_err = rex.session.list_blocks{}
      if not state then error(state_err, 0) end
      local tab
      for _, block in ipairs(state.blocks or {}) do
        if block.block_id == ctx.block_id then
          tab = block.window_id
          break
        end
      end
      if not tab then error("Focus a pane in a tab to toggle Files", 0) end

      for _, block in ipairs(state.blocks or {}) do
        if block.window_id == tab and block.placement == "placed" and block.creator_name == terminal then
          local id = block.block_id
          if id == open_by_tab[tab] or is_files_pane(id) then
            local closed, close_err = rex.call("block.close", { session_id = ctx.session_id, block_id = id })
            if not closed then error(close_err, 0) end
            open_by_tab[tab] = nil
            return { closed = id }
          end
        end
      end

      local directory, err = rex.block.call(terminal, "list_dir", {
        block_id = ctx.block_id,
        limit = 1,
      })
      if not directory then error(err, 0) end
      if directory.status ~= "ok" then
        error("Cannot read the terminal's directory (" .. directory.status .. ")", 0)
      end

      local command = ui.command(browser, {
        source_block = ctx.block_id,
        icons = opts.icons ~= false,
      }, ctx.server)

      local split, split_err = rex.session.new_split{
        anchor_id = ctx.block_id,
        direction = "horizontal",
        side = "after",
        ratio = 0.67,
        focus = true,
        layout = { block = {
          flavor = terminal .. ".shell",
          label = label,
          options = { cwd = directory.path, command = command },
        } },
      }
      if not split then error(split_err, 0) end
      open_by_tab[tab] = split.block_ids[1]
      return split
    end,
  }

  rex.action{
    name = "files_scroll_page",
    title = "Scroll Files by a Page",
    args = { direction = "string" },
    repeats = true,
    run = function(ctx, args)
      local key = page_keys[args.direction]
      if not key then error("Choose up or down", 0) end
      send_navigation(ctx, key)
    end,
  }
  rex.action{
    name = "files_jump_bottom",
    title = "Jump to Last File",
    run = function(ctx)
      send_navigation(ctx, { data = "\27[F", fallback = "pane.send_key", args = { key = "ctrl+e" } })
    end,
  }
  rex.bind("cmd+up", "files_scroll_page", { direction = "up" })
  rex.bind("cmd+down", "files_scroll_page", { direction = "down" })
  rex.bind("cmd+right", "files_jump_bottom")
  if opts.key then rex.bind(opts.key, "open_files") end
end

return M
