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
  local here = viewer:gsub("browser%.lua$", "")
  -- A Rex connection routes block calls to the target, but rex.exec would
  -- check the sender's filesystem. Look for a checkout on the pane's host.
  local function remote_checkout(block, path)
    while path do
      local listing, err = rex.block.call(sidebar.terminal, "list_dir", {
        block_id = block, path = path, prefix = ".git", files = true,
      })
      if not listing then error(err, 0) end
      for _, entry in ipairs(listing.entries or {}) do
        if entry.name == ".git" then
          if entry.file then return true end -- Linked worktree or submodule.
          local git, problem = rex.block.call(sidebar.terminal, "list_dir", {
            block_id = block, path = path .. "/.git", prefix = "HEAD", files = true,
          })
          if not git then error(problem, 0) end
          for _, ref in ipairs(git.entries or {}) do
            if ref.name == "HEAD" and ref.file then return true end
          end
        end
      end
      if path == "/" or path:match("/%.git$") then break end
      path = path:match("^(.*)/[^/]+/?$")
      if path == "" then path = "/" end
    end
    return false
  end
  -- Agent actions can specify a location and selection. Git Log uses the work pane.
  local function open(ctx, target)
    local source = sidebar.source(ctx, "Focus a terminal to open Files")
    local log = target and target.git_log
    local browsing = not (target and target.loc)
      and sidebar.has_status(source.block_id, { id = "files-directory", app = "rex-files" })
    if log and browsing then
      -- Alt+O uses the directory being browsed, including after an SSH jump.
      local sent, err = rex.block.call(sidebar.terminal, "write", { block_id = source.block_id, data = "\27o" })
      if not sent then error(err, 0) end
      return { block_id = source.block_id }
    end
    local directory, err = rex.block.call(sidebar.terminal, "list_dir", { block_id = source.block_id, limit = 1 })
    if not directory then error(err, 0) end
    if directory.status ~= "ok" then error("Cannot read the terminal’s directory (" .. directory.status .. ")", 0) end
    local args = { source_block = source.block_id, work_block = source.block_id, path = directory.path,
      manager = true, icons = opts.icons ~= false }
    local fs
    -- When invoked from a Files pane, its browsed location may be on SSH and
    -- differ from the viewer process's cwd. Resolve it on the viewer host.
    if target and target.loc then
      args.path, args.select, args.work_block = target.loc.path, target.select, nil
      if target.loc.host then args.ssh_host, args.ssh_options = target.loc.host, target.ssh_options end
    elseif browsing then
      args.start_from, args.work_block = source.block_id, nil
    elseif opts.ui.host then
      -- A pane running plain ssh still lists the local shell's directory.
      -- Open the remote machine at the remote shell's directory instead.
      local host = opts.ui.host
      local where = host.where(rex, source.block_id)
      if where.kind == "ssh" and where.ssh and not where.via and host.destination(where.ssh.dest) then
        -- The Files backend there resolves the remote shell's directory.
        fs = assert(loadfile(here .. "location.lua"))(opts.ui)
        local loc, problem = fs.locate(where)
        if not loc then error("Cannot open " .. where.label .. ": " .. tostring(problem), 0) end
        args.ssh_host, args.ssh_options, args.path = where.ssh.dest, where.ssh.argv, loc.path
      end
    end
    if log then
      local checkout
      if ctx.server and not args.ssh_host then
        checkout = remote_checkout(source.block_id, args.path)
      else
        fs = fs or assert(loadfile(here .. "location.lua"))(opts.ui)
        local inside = fs.run({ host = args.ssh_host, path = args.path },
          { "git", "--no-optional-locks", "-C", args.path, "rev-parse", "--is-inside-work-tree" }, { timeout = 5 })
        checkout = inside and inside:match("^true%s*$")
      end
      -- Rex presents action errors as a notice. Never create a fallback pane.
      if not checkout then error("Not in a Git working tree", 0) end
      args.git_log = true
    end
    -- ui.command bundles Files' modules and helpers for another Rex host.
    local command = directories.command(opts.ui.command(viewer, args, ctx.server))
    return assert(opts.ui.open_right_column(source.block_id, {
      ratio = 0.5, focus = true,
      layout = { block = { flavor = sidebar.terminal .. ".shell", label = "📁 Files",
        options = { cwd = directory.path, command = command } } },
    }))
  end
  rex.action{
    name = "open_files", title = "Open Files pane",
    description = "Open a native file pane for a local or SSH directory",
    keywords = "commander browse directory explorer local ssh remote copy move rename delete mkdir",
    run = function(ctx) return open(ctx) end,
  }
  rex.action{
    name = "open_git_log", title = "Open Git Log",
    description = "Open Files on the Git Log tab for the current directory",
    keywords = "files git history commits",
    run = function(ctx) return open(ctx, { git_log = true }) end,
  }
  rex.action{
    name = "open_files_tree", title = "Open Files Tree & Git",
    description = "Browse the file tree, Git history, worktrees and branches",
    keywords = "directory file tree git log history worktrees branches github gitlab issues reviews jobs",
    run = function(ctx) return open(ctx) end,
  }

  -- Agent API: plain tables for rex do --json. Paths may be absolute, ~/…,
  -- ssh://host/path or relative to the work pane, which may itself be in ssh.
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
  if opts.log_key then rex.bind(opts.log_key, "open_git_log") end
end

return M
