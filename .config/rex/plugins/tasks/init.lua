local tasks = {}

function tasks.setup(opts)
  local sidebar = opts.sidebar
  local panes = {}
  -- The store is the backend's tasks module (docs/tasks.md): here for local
  -- boards, and it forwards to board aliases, ssh panes and the master itself.
  local backend = require("dot.backend")
  local function store_run(args, run_opts)
    return backend.run({ exec = rex.exec }, "tasks", args, run_opts)
  end

  local function directory(source)
    local listing, err = rex.block.call(sidebar.terminal, "list_dir", { block_id = source.block_id, limit = 1 })
    if not listing or listing.status ~= "ok" then error(err or "Cannot locate the calling pane’s directory", 0) end
    return listing.path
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
    return "tasks-view-h/" .. text_key(board) .. "/"
  end

  local function show_board(ctx, args, keep_open)
    local board = args and args.board or "local"
    if #board > 128 or not board:match("^[%w][%w_.%-]*$") then error("Invalid task board name", 0) end
    local source, blocks = sidebar.source(ctx, "Focus a pane to open Agent Tasks")
    local project = args and args.project
    if project and project < 1 then error("Choose a positive project ID", 0) end
    local decisions = args and args.decisions
    local base = (decisions and "decisions-" or "") .. board_status(board)
    local pick = args and args.pick
    -- F3 and Ctrl+O are the board's own keys for the two pickers.
    local function pick_in(block_id)
      assert(opts.ui.focus_pane(rex, block_id))
      local sent, problem = rex.block.call(sidebar.terminal, "write", { block_id = block_id, session_id = ctx.session_id,
        data = "\27OR" .. (pick == "folder" and "\15" or "") })
      if not sent then error(problem or "Cannot reach the open board. Press F3 there.", 0) end
      return { block_id = block_id }
    end
    if not decisions and not project and not keep_open and not (args and args.repository) then
      local reports = rex.block.call(sidebar.terminal, "program_status", { block_id = source.block_id })
      for _, record in ipairs(reports and reports.records or {}) do
        local id = record.id or ""
        -- Child readers name their own root. Never fall through to a different board.
        local parent = record.app == "rex-tasks" and id:match("^tasks%-%a+/(%x+)$")
        if parent and not (args and args.board) then
          for _, block in ipairs(blocks) do
            if block.window_id == source.window_id and block.placement == "placed" and
              block.block_id:gsub("^block:", ""):gsub("%-", "") == parent then
              local root = rex.block.call(sidebar.terminal, "program_status", { block_id = block.block_id })
              for _, status in ipairs(root and root.records or {}) do
                if status.app == "rex-tasks" and (status.id or ""):match("^tasks%-view") then
                  if pick then return pick_in(block.block_id) end
                  if panes[status.id] then return panes[status.id].toggle(ctx, source, block.block_id) end
                  assert(opts.ui.focus_pane(rex, block.block_id))
                  return { block_id = block.block_id }
                end
              end
            end
          end
          error("The parent board closed. Open Tasks from the work pane.", 0)
        end
        if record.app == "rex-tasks" and (id:sub(1, #base) == base or
          (not (args and args.board) and id:match("^tasks%-view"))) then
          if pick then return pick_in(source.block_id) end
          local process = rex.block.call(sidebar.terminal, "process", { block_id = source.block_id })
          local foreground = process and process.foreground
          if foreground and record.owner and foreground.name == "rex" and foreground.pid == record.owner.pid then
            if panes[id] then return panes[id].close(ctx, source, source.block_id) end
            assert(opts.ui.close_pane(rex, source.block_id, ctx.session_id))
            return { closed = source.block_id }
          end
        end
      end
    end
    -- Key the split from the launch context. The first screen read resolves
    -- the directory on the board host, just as it does on a bundled viewer.
    local repository = args and args.repository
    local where
    if board == "local" and not ctx.server and not (args and args.local_board) and opts.ui.host then
      where = opts.ui.host.where(rex, source.block_id, nil, { peek = true })
    end
    local ssh = where and where.kind == "ssh" and where or nil
    local cwd = where and where.local_cwd
    if not cwd or cwd == "" then cwd = directory(source) end
    local key = (ctx.server and "h" or ssh and "s" or "l") ..
      text_key((ssh and ssh.id or "") .. "\n" .. (repository or (ssh and ssh.cwd) or cwd))
    local opener = source.block_id:gsub("^block:", ""):gsub("%-", "")
    local status_id = base .. opener .. "/" .. key .. (project and "/" .. project or "")
    local pane = panes[status_id]
    if not pane then
      pane = sidebar.new{
        ui = opts.ui, viewer = opts.root .. "/viewer.lua",
        status = { id = status_id, app = "rex-tasks" },
        label = decisions and "Decisions" or "📋 Tasks",
        full_height = true, ratio = 0.58,
      }
      panes[status_id] = pane
    end
    local existing = pane.find(source, blocks)
    if existing then
      if pick then return pick_in(existing) end
      if keep_open or (args and args.handoff) then return { block_id = existing } end
      return pane.toggle(ctx, source, existing)
    end
    local folder = repository or (ssh and ssh.cwd) or cwd
    local detail = project and ("#" .. project .. (args.title and " · " .. args.title or ""))
      or folder:match("([^/]+)/*$") or folder
    local place = board ~= "local" and board or (ssh and ssh.label) or ctx.server
    return pane.open(ctx, source, { board = board,
      collection = decisions and "decisions" or nil,
      project = project, project_title = args and args.title, status_id = status_id, source_block = source.block_id,
      repository = repository, directory = cwd, ssh = ssh, pick = pick,
      -- The agent in the pane can work on another folder's board. The viewer
      -- asks the store unless the caller named a board or a project.
      locate = board == "local" and not repository and not project and not ssh or nil,
      source_label = source.label or "terminal", source_pane_name = opts.ui.pane_name(rex, source),
      source_program = opts.ui.pane_program(rex, source) },
      { focus = not keep_open and not (args and args.handoff), cwd = cwd,
        detail = place and (place .. " · " .. detail) or detail })
  end

  rex.action{
    name = "open_tasks", title = "Tasks: Toggle",
    description = "Browse agent projects, lanes and tasks",
    keywords = "work tasks agents tracker project board",
    -- local_board = true opens this machine's board even from a pane in ssh.
    args = { board = "string?", project = "integer?", repository = "string?", local_board = "boolean?", handoff = "boolean?" },
    run = function(ctx, args)
      return show_board(ctx, args)
    end,
  }
  rex.bind(opts.key, "open_tasks")

  for name, action in pairs({
    open_task_board = { "Tasks: Open Board…", "Choose from the boards this machine knows", "boards" },
    open_task_folder = { "Tasks: Open Folder…", "Choose a folder and open its projects", "folder" },
  }) do
    rex.action{ name = name, title = action[1], description = action[2],
      keywords = "tasks project board folder repository open find",
      run = function(ctx) return show_board(ctx, { pick = action[3] }) end }
  end

  rex.action{
    name = "open_decisions", title = "Tasks: Decisions",
    description = "Open questions awaiting a user decision",
    keywords = "tasks decisions questions unblock lead",
    args = { board = "string?", project = "integer?", repository = "string?", local_board = "boolean?" },
    run = function(ctx, args)
      args = args or {}
      args.decisions = true
      return show_board(ctx, args)
    end,
  }

  rex.action{
    name = "task_project", title = "Start a shared Tasks project",
    description = "Connect Rex hosts, create or resume one project and open the board",
    args = { repository = "string?", hosts = "string", title = "string", description = "string?", agent = "string?", open = "boolean?" },
    run = function(ctx, args)
      local source = sidebar.source(ctx, "Target the coordinating agent's pane")
      args.directory = directory(source)
      args.pane_name = opts.ui.pane_name(rex, source)
      args.pane_program = opts.ui.pane_program(rex, source)
      -- The GUI server can have a different PATH from a terminal.
      local inventory, problem = rex.call("hosts.list", {})
      if not inventory then error(problem, 0) end
      local server = assert(rex.call("server.status", {}))
      args.inventory, args.instance = inventory.hosts, server.instance_id
      local result, err = store_run({ "--project", source.block_id },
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
        local result, err = store_run({ "--peer", source.block_id, tostring(record.owner.pid), program },
          { stdin = assert(rex.json.encode(args)), timeout = 8 })
        if not result or not result.ok then error(err or (result and result.stderr) or "Codex queue unavailable", 0) end
        return assert(rex.json.decode(result.stdout))
      end
    end
    error("The target pane has no running Codex agent", 0)
  end
  rex.action{ name = "task_contact", title = "Register a Codex task contact",
    args = { thread = "string" }, run = peer }

  -- Mark this host as the Tasks master (once), so every other Rex host finds
  -- it through its own host list (docs/tasks.md).
  rex.action{
    name = "task_master", title = "Tasks: Make Master",
    description = "Hold every shared Tasks board on this host; other Rex hosts find it automatically",
    keywords = "tasks board master host shared cross-host",
    args = { on = "boolean?" },
    run = function(_, args)
      local on = not (args and args.on == false)
      local result, err = store_run({ "--mark-master", on and "on" or "off" }, { timeout = 10 })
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
        local result = store_run({ "--peer", block_id, tostring(record.owner.pid), "codex" },
          { stdin = assert(rex.json.encode({ message = text })), timeout = 8 })
        if result and result.ok then return true end
        -- Only a missing registration is safe to retry through the terminal.
        if result and (result.stderr or ""):find("no registered thread", 1, true) then return "unregistered" end
        return false
      end
    end
  end
  rex.action{ name = "task_message", title = "Deliver a Tasks notice to an agent",
    args = { message = "string" },
    run = function(ctx, args)
      local source = sidebar.source(ctx, "Target the receiving agent's Rex block")
      local receipt = messages().deliver_local(source.block_id, args.message, nil, nil, codex_queue)
      -- The Tasks queue retries held notices at its own pace. A notice typed and
      -- taken back again left nothing behind, so it waits there the same way.
      if receipt.status == "retry" then receipt.status, receipt.retry = "held", true end
      receipt.queued = receipt.status == "queued" or receipt.status == "delivered"
      return receipt
    end }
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
          local result = store_run({ source.block_id, "agent_message" }, { timeout = 10,
            stdin = assert(rex.json.encode({ op = "list", kind = "task", directory = directory(source) })) })
          local ok, reply = pcall(rex.json.decode, result and result.ok and result.stdout or "")
          return ok and reply and reply.items or {}
        end,
      })
      messages().flush(false, codex_queue)
      return receipt
    end,
  }

  -- Precompute the name for the roster, but rename only the caller and
  -- only after the authority accepts its registration.
  local function registration_label(op, source, blocks)
    if op ~= "team" and op ~= "join" and op ~= "recover" then return end
    local used = {}
    for _, other in ipairs(blocks) do
      if other.block_id ~= source.block_id and other.label then used[other.label] = true end
    end
    local name = source.label or ""
    if name:match("^agent%-%w[%w_-]*$") and not used[name] then return end
    local base = op == "join" and "agent-member" or "agent-lead"
    if used[base] or op == "join" then base = base .. "-" .. source.block_id:sub(-8) end
    local candidate, i = base, 2
    while used[candidate] do candidate, i = base .. "-" .. i, i + 1 end
    return candidate
  end

  -- A roster is historical. Add live hints only for exact local matches.
  -- Missing from this session does not mean a remote worker has stopped.
  local function annotate_team(team)
    local current = rex.session.list_blocks{}
    if not current then return end
    local live = {}
    for _, block in ipairs(current.blocks or {}) do live[block.block_id] = block end
    local function annotate(row)
      if not row or not row.block_id or row.block_id:find("@", 1, true) then return end
      local block = live[row.block_id]
      row.in_session = block ~= nil
      if block then
        row.live_name = block.label
        row.live_program = opts.ui.pane_program(rex, block)
      end
    end
    annotate(team.lead)
    for _, row in ipairs(team.members or {}) do annotate(row) end
  end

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
      wip = "integer?", member = "integer?", role = "string?", ttl = "integer?", question = "integer?",
      priority = "integer?", repo = "string?", path = "string?", revision = "integer?",
    },
    run = function(ctx, args)
      local source, blocks = sidebar.source(ctx, "Target the calling agent's Rex block")
      local label = registration_label(args.op, source, blocks)
      local actor = args.agent or label or source.label or "agent"
      args.agent = nil
      -- Retry held agent messages while agents are active (at most every 15 s).
      pcall(function()
        messages().flush(false, codex_queue)
        messages().collect(false, codex_queue) -- messages the master holds for this host
      end)
      args.directory = directory(source)
      args.pane_name = label or opts.ui.pane_name(rex, source)
      args.pane_program = opts.ui.pane_program(rex, source)
      local wait = args.op == "wait" and (args.timeout or 15) or args.timeout or 0
      local timeout = 8 + math.max(0, math.min(wait, 60))
      if args.board and args.board ~= "local" then timeout = timeout + 8 end
      local result, err = store_run({ source.block_id, actor },
        { stdin = assert(rex.json.encode(args)), timeout = timeout })
      if not result or not result.ok then error(err or (result and result.stderr) or "Tracker unavailable", 0) end
      local reply = assert(rex.json.decode(result.stdout))
      if label then
        local ok, problem = rex.session.set_block_label{ block_id = source.block_id, label = label }
        if not ok then reply.label_error = problem or "Registered, but could not label this pane" end
      end
      if reply.team or reply.wip then annotate_team(reply.team or reply) end
      -- Rex encodes an empty Lua table as {}. Keep items consistently array-typed when present.
      if reply.count == 0 then reply.items = nil end
      return reply
    end,
  }
end

return tasks
