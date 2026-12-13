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
  -- target (agent actions): { loc = location, select = path, ssh_options = argv }.
  local function open(ctx, target)
    local source = sidebar.source(ctx, "Focus a terminal to open Files")
    local directory, err = rex.block.call(sidebar.terminal, "list_dir", { block_id = source.block_id, limit = 1 })
    if not directory then error(err, 0) end
    if directory.status ~= "ok" then error("Cannot read the terminal’s directory (" .. directory.status .. ")", 0) end
    local args = { source_block = source.block_id, work_block = source.block_id, path = directory.path,
      manager = true, icons = opts.icons ~= false }
    -- When invoked from a Files pane, its browsed location may be on SSH and
    -- differ from the viewer process's cwd. Resolve it on the viewer host.
    if target and target.loc then
      args.path, args.select = target.loc.path, target.select
      if target.loc.host then args.ssh_host, args.ssh_options = target.loc.host, target.ssh_options end
    elseif sidebar.has_status(source.block_id, { id = "files-directory", app = "rex-files" }) then
      args.start_from = source.block_id
    elseif opts.ui.host then
      -- A pane running plain ssh still lists the local shell's directory.
      -- Open the remote machine at the remote shell's directory instead.
      local host = opts.ui.host
      local where = host.where(rex, source.block_id)
      if where.kind == "ssh" and where.ssh and not where.via and host.destination(where.ssh.dest) then
        local cwd = where.cwd or ""
        local result, problem = host.exec(where, { "sh", "-c",
          'case $1 in "~") set -- "$HOME" ;; "~/"*) set -- "$HOME/${1#??}" ;; esac; '
            .. 'CDPATH= cd -P -- "${1:-$HOME}" 2>/dev/null || cd; pwd -P', "rex-files", cwd }, { timeout = 10 })
        local path = result and result.ok and result.stdout:match("^(/[^\n]*)")
        if not path then
          error("Cannot open " .. where.label .. ": " .. ((result and result.message) or problem
            or (result and result.stderr) or "SSH failed"), 0)
        end
        args.ssh_host, args.ssh_options, args.path = where.ssh.dest, where.ssh.argv, path
      end
    end
    -- ui.command bundles Files' modules and helpers for another Rex host.
    local command = directories.command(opts.ui.command(viewer, args, ctx.server))
    return assert(rex.session.new_split{
      anchor_id = source.block_id, direction = "horizontal", side = "after", ratio = 0.5, focus = true,
      layout = { block = { flavor = sidebar.terminal .. ".shell", label = "📁 Files",
        options = { cwd = directory.path, command = command } } },
    })
  end
  rex.action{
    name = "open_files", title = "Open Files pane",
    description = "Open a native file pane for a local or SSH directory",
    keywords = "commander browse directory explorer local ssh remote copy move rename delete mkdir",
    run = function(ctx) return open(ctx) end,
  }
  rex.action{
    name = "open_files_tree", title = "Open Files Tree & Git",
    description = "Browse the file tree, Git history, worktrees and branches",
    keywords = "directory file tree git log history worktrees branches github gitlab issues reviews jobs",
    run = function(ctx) return open(ctx) end,
  }

  -- Agent API: plain tables for rex do --json. Paths may be absolute, ~/…,
  -- ssh://host/path or relative to the work pane, which may itself be in ssh.
  local here = viewer:gsub("browser%.lua$", "")
  local function files_api(ctx)
    local fs = assert(loadfile(here .. "location.lua"))(opts.ui)
    local ops = assert(loadfile(here .. "operations.lua"))().new(fs)
    local source = sidebar.source(ctx, "Target a terminal pane")
    local function base()
      local where = opts.ui.host and opts.ui.host.where(rex, source.block_id)
      if where and where.kind ~= "local" then return fs.locate(where) end
      local dir = rex.block.call(sidebar.terminal, "list_dir", { block_id = source.block_id, limit = 1 })
      if dir and dir.status == "ok" and dir.path then return { path = dir.path } end
      return nil, "Cannot read the pane's directory"
    end
    return assert(loadfile(here .. "agent.lua"))().new(fs, ops, base), fs
  end
  local function call(method)
    return function(ctx, args)
      local api = files_api(ctx)
      local result, err = api[method](args or {})
      if not result then error(err or "Files request failed", 0) end
      return result
    end
  end
  rex.action{ name = "files_list", title = "List a directory (agents)",
    description = "List a local or SSH directory as JSON", args = { path = "string?", hidden = "boolean?" }, run = call("list") }
  rex.action{ name = "files_info", title = "Describe a file (agents)",
    description = "Kind, size, mode and modified time of one entry", args = { path = "string" }, run = call("info") }
  rex.action{ name = "files_copy", title = "Copy files (agents)",
    description = "Copy entries into a directory without overwriting; one result per entry",
    args = { from = "string", to = "string", name = "string?" }, run = call("copy") }
  rex.action{ name = "files_move", title = "Move files (agents)",
    description = "Move entries into a directory without overwriting; one result per entry",
    args = { from = "string", to = "string", name = "string?" }, run = call("move") }
  local function open_at(ctx, args, reveal)
    local api, fs = files_api(ctx)
    local loc, err = api.resolve(args.path)
    if not loc then error(err, 0) end
    local select
    if reveal then
      select = loc.path
      loc = { host = loc.host, path = loc.path:match("^(.*)/[^/]+/*$") or "/" }
      if loc.path == "" then loc.path = "/" end
    end
    local result = open(ctx, { loc = loc, select = select or args.select,
      ssh_options = loc.host and fs.ssh_options and fs.ssh_options[loc.host] or nil })
    return { block_id = result and result.block_ids and result.block_ids[1], location = fs.format(loc),
      selected = select or args.select }
  end
  rex.action{ name = "files_open", title = "Open Files at a location (agents)",
    description = "Open a Files pane beside the pane at a local or SSH directory",
    args = { path = "string?", select = "string?" }, run = function(ctx, args) return open_at(ctx, args or {}, false) end }
  rex.action{ name = "files_reveal", title = "Reveal a file in Files (agents)",
    description = "Open a Files pane at a file's directory with the file selected",
    args = { path = "string" }, run = function(ctx, args) return open_at(ctx, args or {}, true) end }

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
