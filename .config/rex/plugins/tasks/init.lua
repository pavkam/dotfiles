local tasks = {}

function tasks.setup(opts)
  local sidebar = opts.sidebar
  local panes = {}
  local store = opts.root .. "/store.py"

  local function show_board(ctx, args, keep_open)
    local board = args and args.board or "local"
    if #board > 128 or not board:match("^[%w][%w_.%-]*$") then error("Invalid task board name", 0) end
    local pane = panes[board]
    if not pane then
      pane = sidebar.new{
        ui = opts.ui, viewer = opts.root .. "/viewer.lua",
        status = { id = board == "local" and "tasks-view" or "tasks-view-" .. board, app = "rex-tasks" },
        label = board == "local" and "Agent Tasks" or "Agent Tasks · " .. board, ratio = 0.58,
      }
      panes[board] = pane
    end
    local source, blocks = sidebar.source(ctx, "Focus a pane to open Agent Tasks")
    local existing = pane.find(source, blocks)
    if existing then
      if keep_open then return { block_id = existing } end
      return pane.close(ctx, source, existing)
    end
    return pane.open(ctx, source, { store = store, board = board, source_block = source.block_id,
      source_label = source.label or "terminal", source_pane_name = opts.ui.pane_name(rex, source) },
      { focus = not keep_open })
  end

  rex.action{
    name = "open_tasks", title = "Toggle Agent Tasks",
    description = "Browse agent projects, lanes and tasks",
    keywords = "work tasks agents tracker project board",
    args = { board = "string?" },
    run = function(ctx, args)
      return show_board(ctx, args)
    end,
  }
  rex.bind(opts.key, "open_tasks")

  rex.action{
    name = "task_project", title = "Start a shared Tasks project",
    description = "Connect Rex hosts, create or resume one project and open the board",
    args = { hosts = "string", title = "string", description = "string?", agent = "string?", open = "boolean?" },
    run = function(ctx, args)
      local source = sidebar.source(ctx, "Target the coordinating agent's pane")
      args.pane_name = opts.ui.pane_name(rex, source)
      -- The GUI server can have a different PATH from a terminal.
      local inventory, problem = rex.call("hosts.list", {})
      if not inventory then error(problem, 0) end
      local server = assert(rex.call("server.status", {}))
      args.inventory, args.instance = inventory.hosts, server.instance_id
      local result, err = rex.exec({ "python3", opts.root .. "/project.py", source.block_id },
        { stdin = assert(rex.json.encode(args)), timeout = 100 })
      if not result or not result.ok then error(err or (result and result.stderr) or "Cannot start project", 0) end
      local project = assert(rex.json.decode(result.stdout))
      if args.open ~= false then
        -- An unavailable split must never turn a successful project creation into an ambiguous failure.
        local ok, pane = pcall(show_board, ctx, project, true)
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
        local result, err = rex.exec({ "python3", opts.root .. "/peer.py", source.block_id,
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

  rex.action{
    name = "task_tracker", title = "Agent Tasks API",
    description = "Read or update the tracker from an agent's Rex block",
    args = {
      op = "string", board = "string?", kind = "string?", id = "integer?", parent = "integer?",
      title = "string?", description = "string?", status = "string?", color = "string?", icon = "string?",
      requires = "integer?", superseded_by = "integer?", project = "integer?", lane = "integer?",
      limit = "integer?", cursor = "integer?", version = "integer?", agent = "string?",
      query = "string?", tab = "string?", live = "boolean?", since = "integer?", since_watch = "integer?", folded = "string?", actor_event = "integer?",
      due = "string?", delay = "integer?", location = "string?", artifact = "integer?", timeout = "integer?",
      priority = "integer?", repo = "string?", path = "string?", revision = "integer?",
    },
    run = function(ctx, args)
      local source = sidebar.source(ctx, "Target the calling agent's Rex block")
      local actor = args.agent or source.label or "agent"
      args.agent = nil
      args.pane_name = opts.ui.pane_name(rex, source)
      local wait = args.op == "wait" and (args.timeout or 15) or args.timeout or 0
      local timeout = 8 + math.max(0, math.min(wait, 60))
      if args.board and args.board ~= "local" then timeout = timeout + 8 end
      local result, err = rex.exec({ "python3", store, source.block_id, actor },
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
