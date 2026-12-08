local M = {}
local page_keys = {
  up = { data = "\27[5~", fallback = "client.prompt.previous" },
  down = { data = "\27[6~", fallback = "client.prompt.next" },
}

local function send_navigation(sidebar, status, ctx, key)
  if sidebar.has_status(ctx.block_id, status) then
    local written, err = rex.block.call(sidebar.terminal, "write", { block_id = ctx.block_id, data = key.data })
    if not written then error(err, 0) end
  elseif ctx.client_id then
    rex.client.queue(key.fallback, key.args)
  end
end

function M.setup(opts)
  local sidebar = opts.sidebar
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = assert(opts.browser, "Pass the absolute path to browser.lua"),
    status = { id = "files-view", app = "rex-files" },
    label = "📁 Files",
    ratio = 0.67,
  }

  rex.action{
    name = "open_files",
    title = "Toggle Files",
    description = "Toggle a file tree for this tab",
    keywords = "open close browse directory file tree explorer",
    run = function(ctx)
      local source, blocks = sidebar.source(ctx, "Focus a pane in a tab to toggle Files")
      local existing = pane.find(source, blocks)
      if existing then return pane.close(ctx, source, existing) end

      local directory, err = rex.block.call(sidebar.terminal, "list_dir", {
        block_id = source.block_id,
        limit = 1,
      })
      if not directory then error(err, 0) end
      if directory.status ~= "ok" then
        error("Cannot read the terminal's directory (" .. directory.status .. ")", 0)
      end
      return pane.open(ctx, source, {
        source_block = source.block_id,
        icons = opts.icons ~= false,
      }, { cwd = directory.path })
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
      send_navigation(sidebar, pane.status, ctx, key)
    end,
  }
  rex.action{
    name = "files_jump_bottom",
    title = "Jump to Last File",
    run = function(ctx)
      send_navigation(sidebar, pane.status, ctx, { data = "\27[F", fallback = "pane.send_key", args = { key = "ctrl+e" } })
    end,
  }
  rex.bind("cmd+up", "files_scroll_page", { direction = "up" })
  rex.bind("cmd+down", "files_scroll_page", { direction = "down" })
  rex.bind("cmd+right", "files_jump_bottom")
  if opts.key then rex.bind(opts.key, "open_files") end
end

return M
