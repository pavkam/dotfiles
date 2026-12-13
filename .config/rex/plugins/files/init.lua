local M = {}
local page_keys = {
  up = { data = "\27[5~", fallback = "client.prompt.previous" },
  down = { data = "\27[6~", fallback = "client.prompt.next" },
}

local viewers = { ["rex-files"] = true, ["rex-file-detail"] = true, ["rex-git-log"] = true, ["rex-commit"] = true }
local function send_navigation(sidebar, ctx, key)
  local status = rex.block.call(sidebar.terminal, "program_status", { block_id = ctx.block_id })
  for _, program in ipairs(status and status.records or {}) do
    if viewers[program.app] then
      local written, err = rex.block.call(sidebar.terminal, "write", { block_id = ctx.block_id, data = key.data })
      if not written then error(err, 0) end
      return
    end
  end
  if ctx.client_id then rex.client.queue(key.fallback, key.args) end
end

function M.setup(opts)
  local sidebar = opts.sidebar
  local viewer = assert(opts.browser, "Pass the absolute path to browser.lua")
  local directories = dofile((viewer:gsub("browser%.lua$", "directory_panes.lua")))
  local function open(tree)
    return function(ctx)
      local source = sidebar.source(ctx, "Focus a terminal to open Files")
      local directory, err = rex.block.call(sidebar.terminal, "list_dir", { block_id = source.block_id, limit = 1 })
      if not directory then error(err, 0) end
      if directory.status ~= "ok" then error("Cannot read the terminal’s directory (" .. directory.status .. ")", 0) end
      local args = { source_block = source.block_id, work_block = source.block_id, path = directory.path,
        manager = true, tree = tree, icons = opts.icons ~= false }
      -- When invoked from a Files pane, its browsed location may be on SSH and
      -- differ from the viewer process's cwd. Resolve it on the viewer host.
      if sidebar.has_status(source.block_id, { id = "files-directory", app = "rex-files" }) then
        args.start_from = source.block_id
      end
      if ctx.server then
        local function read(name)
          local file = assert(io.open((viewer:gsub("browser%.lua$", name)), "r"))
          local data = file:read("*a")
          file:close()
          return data
        end
        args.hosted_bundle = { lua = read("hosted.lua"), py = read("hosted.py"), find = read("find.py") }
        args.manager_bundle = {}
        for _, name in ipairs({ "location", "operations", "archive", "commander", "file_panes", "places", "directory_panes", "transfer_ui" }) do
          args.manager_bundle[name] = read(name .. ".lua")
        end
      end
      local command = directories.command(opts.ui.command(viewer, args, ctx.server))
      return assert(rex.session.new_split{
        anchor_id = source.block_id, direction = "horizontal", side = "after", ratio = 0.5, focus = true,
        layout = { block = { flavor = sidebar.terminal .. ".shell", label = "📁 Files",
          options = { cwd = directory.path, command = command } } },
      })
    end
  end
  rex.action{
    name = "open_files", title = "Open Files pane",
    description = "Open a native file pane for a local or SSH directory",
    keywords = "commander browse directory explorer local ssh remote copy move rename delete mkdir",
    run = open(false),
  }
  rex.action{
    name = "open_files_tree", title = "Open Files Tree & Git",
    description = "Browse the file tree, Git history, worktrees and branches",
    keywords = "directory file tree git log history worktrees branches github gitlab issues reviews jobs",
    run = open(true),
  }

  rex.action{
    name = "files_scroll_page",
    title = "Scroll Files by a Page",
    args = { direction = "string" },
    repeats = true,
    run = function(ctx, args)
      local key = page_keys[args.direction]
      if not key then error("Choose up or down", 0) end
      send_navigation(sidebar, ctx, key)
    end,
  }
  rex.action{
    name = "files_jump_bottom",
    title = "Jump to Last File",
    run = function(ctx)
      send_navigation(sidebar, ctx, { data = "\27[F", fallback = "pane.send_key", args = { key = "ctrl+e" } })
    end,
  }
  rex.bind("cmd+up", "files_scroll_page", { direction = "up" })
  rex.bind("cmd+down", "files_scroll_page", { direction = "down" })
  rex.bind("cmd+right", "files_jump_bottom")
  if opts.key then rex.bind(opts.key, "open_files") end
end

return M
