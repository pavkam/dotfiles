local tasks = {}

function tasks.setup(opts)
  local sidebar = opts.sidebar
  local panes = {}
  local store = opts.root .. "/store.lua"

  local lua_path
  local function interpreter()
    if not lua_path then
      local result, err = rex.exec({ "/bin/sh", "-c",
        'PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:$HOME/.local/bin"; command -v lua' })
      if not result or not result.ok then error(err or "Install Lua on the Rex server", 0) end
      lua_path = assert(result.stdout:match("^(/[^\n]+)"), "Cannot locate Lua on the Rex server")
    end
    return lua_path
  end

  local function directory(source)
    local listing, err = rex.block.call(sidebar.terminal, "list_dir", { block_id = source.block_id, limit = 1 })
    if not listing or listing.status ~= "ok" then error(err or "Cannot locate the calling pane’s directory", 0) end
    return listing.path
  end

  -- A local pane running plain ssh still lists the local shell's directory.
  -- Resolve the repository on the remote machine instead, from its cwd, and
  -- route board reads through the pane's own ssh options.
  -- Same rule as repository.root: the main worktree inside Git, else the
  -- nearest .tasks above, else the directory. The remote may lack Lua rocks.
  local remote_root = [=[
    case $1 in "~") set -- "$HOME" ;; "~/"*) set -- "$HOME/${1#\~/}" ;; "") set -- "$HOME" ;; esac
    CDPATH= cd -P -- "$1" || exit 1
    if common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
      case $common in */.git) dirname -- "$common" ;; *) printf '%s\n' "$common" ;; esac
      exit
    fi
    base=$(pwd -P)
    while [ ! -d .tasks ]; do
      [ "$(pwd -P)" = / ] && { printf '%s\n' "$base"; exit; }
      cd .. || exit 1
    done
    pwd -P
  ]=]
  local remote_store = 'export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; '
    .. 'exec lua "${XDG_CONFIG_HOME:-$HOME/.config}/rex/plugins/tasks/store.lua" --stdio'
  local function remote_target(source, explicit)
    local host = opts.ui.host
    local where = host and host.where(rex, source.block_id)
    if not where or where.kind ~= "ssh" or not where.ssh then return end
    local root = explicit
    if not root then
      local result, err, reason = host.exec(where, { "sh", "-c", remote_root, "rex-tasks", where.cwd or "" }, { timeout = 10 })
      if not result or not result.ok then
        error("Cannot read the repository on " .. where.label .. ": " .. ((result and result.message) or err
          or (result and result.stderr) or reason or "SSH failed"), 0)
      end
      root = result.stdout:match("^(/[^\n]*)")
      if not root then error("Cannot read the repository on " .. where.label, 0) end
    end
    return { path = root, host = where.label, id = where.id,
      command = assert(host.command(where, { "sh", "-c", remote_store })) }
  end

  -- A short stable key for text, in arithmetic that LuaJIT and Lua 5.x agree on.
  local function text_key(text)
    local a, b = 7, 13
    for i = 1, #text do
      local c = text:byte(i)
      a, b = (a * 31 + c) % 2147483629, (b * 37 + c) % 2147483587
    end
    return ("%08x%08x"):format(a, b)
  end

  -- Rex accepts up to 32 bytes per component of a program status ID.
  local function board_status(board)
    if #board <= 32 then return "tasks-view/" .. board .. "/" end
    local digest, err = rex.exec({ interpreter(), store, "--digest", board })
    if not digest or not digest.ok then error(err or "Cannot identify task board", 0) end
    return "tasks-view-h/" .. assert(rex.json.decode(digest.stdout)).digest:sub(1, 30) .. "/"
  end

  local function show_board(ctx, args, keep_open)
    local board = args and args.board or "local"
    if #board > 128 or not board:match("^[%w][%w_.%-]*$") then error("Invalid task board name", 0) end
    local source, blocks = sidebar.source(ctx, "Focus a pane to open Agent Tasks")
    local project = args and args.project
    if project and project < 1 then error("Choose a positive project ID", 0) end
    local base = board_status(board)
    if not project and not keep_open and not (args and args.repository) then
      local reports = rex.block.call(sidebar.terminal, "program_status", { block_id = source.block_id })
      for _, record in ipairs(reports and reports.records or {}) do
        local id = record.id or ""
        if record.app == "rex-tasks" and (id:sub(1, #base) == base or
          (not (args and args.board) and id:match("^tasks%-view"))) then
          local process = rex.block.call(sidebar.terminal, "process", { block_id = source.block_id })
          local foreground = process and process.foreground
          if foreground and record.owner and foreground.name == "rex" and foreground.pid == record.owner.pid then
            assert(rex.call("block.close", { session_id = ctx.session_id, block_id = source.block_id }))
            return { closed = source.block_id }
          end
        end
      end
    end
    local cwd = directory(source)
    local target
    -- ctx.server: the pane lives on another Rex host while this action, and every
    -- rex.exec in it, runs on the client's machine. The bundled viewer resolves
    -- the board on that host from the pane's directory instead.
    local hosted = board == "local" and ctx.server ~= nil
    local remote = board == "local" and not hosted and not (args and args.local_board)
      and remote_target(source, args and args.repository)
    if hosted then
      target = { key = "h" .. text_key(cwd .. "\n" .. (args and args.repository or "")) }
    elseif remote then
      local digest, err = rex.exec({ interpreter(), store, "--digest", remote.id .. ":" .. remote.path })
      if not digest or not digest.ok then error(err or "Cannot identify task board", 0) end
      target = { repository = remote, key = assert(rex.json.decode(digest.stdout)).digest:sub(1, 24) }
    else
      local resolved, problem = rex.exec({ interpreter(), store, "--resolve", board, cwd,
        args and args.repository or "" })
      if not resolved or not resolved.ok then error(problem or (resolved and resolved.stderr) or "Cannot locate task repository", 0) end
      target = assert(rex.json.decode(resolved.stdout))
    end
    local opener = source.block_id:gsub("^block:", ""):gsub("%-", "")
    local status_id = base .. opener .. "/" .. target.key .. (project and "/" .. project or "")
    local pane = panes[status_id]
    if not pane then
      pane = sidebar.new{
        ui = opts.ui, viewer = opts.root .. "/viewer.lua",
        status = { id = status_id, app = "rex-tasks" },
        label = board == "local" and "Agent Tasks" or "Agent Tasks · " .. board,
        full_height = true, ratio = 0.58,
      }
      panes[status_id] = pane
    end
    local existing = pane.find(source, blocks)
    if existing then
      if keep_open then return { block_id = existing } end
      return pane.close(ctx, source, existing)
    end
    return pane.open(ctx, source, { lua = not hosted and interpreter() or nil, store = store, board = board,
      project = project, project_title = args and args.title, status_id = status_id, source_block = source.block_id,
      repository = hosted and args and args.repository or target.repository, directory = hosted and cwd or nil,
      source_label = source.label or "terminal", source_pane_name = opts.ui.pane_name(rex, source) },
      { focus = not keep_open, cwd = board == "local" and not remote and not hosted and target.repository or cwd })
  end

  rex.action{
    name = "open_tasks", title = "Toggle Agent Tasks",
    description = "Browse agent projects, lanes and tasks",
    keywords = "work tasks agents tracker project board",
    -- local_board = true opens this machine's board even from a pane in ssh.
    args = { board = "string?", project = "integer?", repository = "string?", local_board = "boolean?" },
    run = function(ctx, args)
      return show_board(ctx, args)
    end,
  }
  rex.bind(opts.key, "open_tasks")

  rex.action{
    name = "task_project", title = "Start a shared Tasks project",
    description = "Connect Rex hosts, create or resume one project and open the board",
    args = { repository = "string?", hosts = "string", title = "string", description = "string?", agent = "string?", open = "boolean?" },
    run = function(ctx, args)
      local source = sidebar.source(ctx, "Target the coordinating agent's pane")
      args.directory = directory(source)
      args.pane_name = opts.ui.pane_name(rex, source)
      -- The GUI server can have a different PATH from a terminal.
      local inventory, problem = rex.call("hosts.list", {})
      if not inventory then error(problem, 0) end
      local server = assert(rex.call("server.status", {}))
      args.inventory, args.instance = inventory.hosts, server.instance_id
      local result, err = rex.exec({ interpreter(), store, "--project", source.block_id },
        { stdin = assert(rex.json.encode(args)), timeout = 100 })
      if not result or not result.ok then error(err or (result and result.stderr) or "Cannot start project", 0) end
      local project = assert(rex.json.decode(result.stdout))
      if args.open ~= false then
        -- An unavailable split must never turn a successful project creation into an ambiguous failure.
        local ok, pane = pcall(show_board, ctx, { board = project.board, project = project.id, title = project.title }, true)
        if ok and pane then
          project.viewer = pane.block_id or (pane.block_ids and pane.block_ids[1])
        else
          project.viewer_error = tostring(pane or "Cannot open board")
        end
      end
      return project
    end,
  }

  local function peer(ctx, args)
    local source = sidebar.source(ctx, "Target the receiving Codex pane")
    local reports = rex.block.call(sidebar.terminal, "program_status", { block_id = source.block_id })
    for _, record in ipairs(reports and reports.records or {}) do
      if (record.effective_app or record.app) == "codex" and record.owner and record.owner.pid then
        local process = rex.block.call(sidebar.terminal, "process", { block_id = source.block_id })
        local fg = process and process.foreground
        local program = fg and fg.pid == record.owner.pid and fg.name == "codex" and fg.path or "codex"
        local result, err = rex.exec({ interpreter(), store, "--peer", source.block_id,
          tostring(record.owner.pid), program }, { stdin = assert(rex.json.encode(args)), timeout = 8 })
        if not result or not result.ok then error(err or (result and result.stderr) or "Codex queue unavailable", 0) end
        return assert(rex.json.decode(result.stdout))
      end
    end
    error("The target pane has no running Codex agent", 0)
  end
  rex.action{ name = "task_contact", title = "Register a Codex task contact",
    args = { thread = "string" }, run = peer }
  rex.action{ name = "task_message", title = "Queue a message for a Codex peer",
    args = { message = "string" }, run = peer }

  -- Mark this host as the Tasks master (once), so every other Rex host finds
  -- it through its own host list (see discovery.lua).
  rex.action{
    name = "task_master", title = "Make this host the Tasks master",
    description = "Hold every shared Tasks board on this host; other Rex hosts find it automatically",
    keywords = "tasks board master host shared cross-host",
    args = { on = "boolean?" },
    run = function(_, args)
      local on = not (args and args.on == false)
      local code = ("package.path = %q .. '/?.lua;' .. package.path\n"
        .. "print(require('json').encode(require('discovery').mark_master(%s)))"):format(opts.root, tostring(on))
      local result, err = rex.exec({ interpreter(), "-e", code }, { timeout = 10 })
      if not result or not result.ok then error(err or (result and result.stderr) or "Cannot mark the master", 0) end
      return assert(rex.json.decode(result.stdout))
    end,
  }

  -- Agent-to-agent messages across hosts (see messages.lua).
  -- Loaded on first use, next to this file when opts.root is relative (tests).
  local messages_module
  local function messages()
    if not messages_module then
      local loaded = loadfile(opts.root .. "/messages.lua")
      if not loaded then
        local here = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/")
        loaded = here and loadfile(here .. "/messages.lua")
      end
      messages_module = assert(loaded, "Agent messages need tasks/messages.lua")()
    end
    return messages_module
  end
  local function codex_queue(block_id, text)
    local reports = rex.block.call(sidebar.terminal, "program_status", { block_id = block_id })
    for _, record in ipairs(reports and reports.records or {}) do
      if (record.effective_app or record.app) == "codex" and record.owner and record.owner.pid then
        local result = rex.exec({ interpreter(), store, "--peer", block_id, tostring(record.owner.pid), "codex" },
          { stdin = assert(rex.json.encode({ message = text })), timeout = 8 })
        return result and result.ok
      end
    end
  end
  rex.action{
    name = "agent_message", title = "Message an agent",
    description = "Send a message to an agent pane by label or block ID, on this or another Rex host",
    keywords = "agent message send notify peer handoff",
    args = { to = "string?", message = "string?", from = "string?", from_block = "string?", flush = "boolean?",
      hold_here = "boolean?", pull = "string?" },
    run = function(ctx, args)
      if args.pull then return { items = messages().pull(args.pull) } end
      if args.flush then
        local delivered = messages().flush(true, codex_queue)
        for _, receipt in ipairs(messages().collect(true, codex_queue)) do delivered[#delivered + 1] = receipt end
        return { delivered = delivered, pending = #messages().pending() }
      end
      local source = ctx.block_id and sidebar.source(ctx, "Target the sending agent's Rex block")
      local from_block = args.from_block or (source and source.block_id
        and (source.block_id .. "@" .. messages().origin()) or nil)
      local receipt = messages().send({
        to = args.to, message = args.message, codex = codex_queue, hold_here = args.hold_here,
        from = args.from or (source and source.label) or "agent", from_block = from_block,
        rows = function()
          if not source then return {} end
          local result = rex.exec({ interpreter(), store, source.block_id, "agent_message" }, { timeout = 10,
            stdin = assert(rex.json.encode({ op = "list", kind = "task", directory = directory(source) })) })
          local ok, reply = pcall(rex.json.decode, result and result.ok and result.stdout or "")
          return ok and reply and reply.items or {}
        end,
      })
      messages().flush(false, codex_queue)
      return receipt
    end,
  }

  rex.action{
    name = "task_tracker", title = "Agent Tasks API",
    description = "Read or update the tracker from an agent's Rex block",
    args = {
      op = "string", repository = "string?", board = "string?", kind = "string?", id = "integer?", parent = "integer?",
      title = "string?", description = "string?", status = "string?", color = "string?", icon = "string?",
      requires = "integer?", superseded_by = "integer?", project = "integer?", lane = "integer?",
      limit = "integer?", cursor = "integer?", version = "integer?", agent = "string?",
      query = "string?", tab = "string?", live = "boolean?", since = "integer?", since_watch = "integer?", folded = "string?", actor_event = "integer?",
      hide_finished = "boolean?",
      due = "string?", delay = "integer?", location = "string?", artifact = "integer?", timeout = "integer?",
      priority = "integer?", repo = "string?", path = "string?", revision = "integer?",
    },
    run = function(ctx, args)
      local source = sidebar.source(ctx, "Target the calling agent's Rex block")
      local actor = args.agent or source.label or "agent"
      args.agent = nil
      -- Retry held agent messages while agents are active (at most every 15 s).
      pcall(function()
        messages().flush(false, codex_queue)
        messages().collect(false, codex_queue) -- messages the master holds for this host
      end)
      args.directory = directory(source)
      args.pane_name = opts.ui.pane_name(rex, source)
      local wait = args.op == "wait" and (args.timeout or 15) or args.timeout or 0
      local timeout = 8 + math.max(0, math.min(wait, 60))
      if args.board and args.board ~= "local" then timeout = timeout + 8 end
      local result, err = rex.exec({ interpreter(), store, source.block_id, actor },
        { stdin = assert(rex.json.encode(args)), timeout = timeout })
      if not result or not result.ok then error(err or (result and result.stderr) or "Tracker unavailable", 0) end
      local reply = assert(rex.json.decode(result.stdout))
      -- Rex encodes an empty Lua table as {}. Keep items consistently array-typed when present.
      if reply.count == 0 then reply.items = nil end
      return reply
    end,
  }
end

return tasks
