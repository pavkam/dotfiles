local M = {}

function M.setup(opts)
  local sidebar = opts.sidebar
  local G = opts.ui.glyphs
  local forward = dofile((opts.viewer:gsub("viewer%.lua$", "forward.lua")))
  local pane = sidebar.new{
    ui = opts.ui,
    viewer = assert(opts.viewer, "Pass the absolute path to viewer.lua"),
    status = { id = "activity", app = "rex-activity" },
    label = G.chart_bar + "Activity",
    full_height = true, ratio = opts.ratio or 0.62,
  }

  local function toggle(ctx)
    local source, blocks = sidebar.source(ctx, "Focus a pane to open Activity")
    local existing = pane.find(source, blocks)
    if existing then return pane.toggle(ctx, source, existing) end
    local args = { source_block = source.block_id, icons = opts.icons ~= false, forward = forward.route(rex, ctx),
      interval = opts.interval, network = opts.network ~= false }
    -- ui.command bundles processes.lua and ports.lua for another Rex host.
    return pane.open(ctx, source, args, { detail = ctx.server or source.label or "Local" })
  end

  rex.action{
    name = "open_activity",
    title = "Toggle Activity",
    description = "Inspect the terminal’s process tree or all your processes, manage port forwards, and monitor CPU, memory and network",
    keywords = "activity monitor cpu memory network cycles ports forwarding ipc processes connections wall dashboard top",
    run = toggle,
  }
  rex.bind(opts.key or "ctrl+space>a", "open_activity")

  rex.action{ name = "activity_forward", title = "Map an Activity port (remote viewer)",
    args = { client = "string", server = "string", session = "string", port = "integer", target = "string" },
    run = function(_, args) return forward.listen(rex, args) end }

  -- Agent API: plain tables for rex do --json, on the machine the pane is on.
  local agent = assert(loadfile((opts.viewer:gsub("viewer%.lua$", "agent.lua"))))()
  local function place_of(ctx)
    local source = sidebar.source(ctx, "Target a terminal pane")
    local host = opts.ui.host
    local where = host and host.where(rex, source.block_id)
    local remote = where and where.kind ~= "local" and where.kind ~= "unreachable" and where or nil
    local root
    if not remote then
      local info = rex.block.call("com.superlogical.terminal", "process", { block_id = source.block_id })
      local fg = info and (info.foreground or info.child)
      root = fg and fg.pid
    end
    local place = { label = remote and (host.label(remote) or remote.label) or "local", remote = remote ~= nil, root = root }
    local run = {}
    function run.backend(args, timeout)
      return require("dot.backend").run({ exec = rex.exec, host = host, where = remote }, "activity", args,
        { timeout = timeout, stdin = "" })
    end
    -- A signal is a single kill; over SSH the remote login shell finds its own.
    function run.exec(argv, timeout)
      if remote then return host.exec(remote, argv, { timeout = timeout }) end
      return rex.exec(argv, { timeout = timeout })
    end
    return agent.new(place, run)
  end
  local function call(method)
    return function(ctx, args)
      local result, err = place_of(ctx)[method](args or {})
      if not result then error(err or "Activity request failed", 0) end
      return result
    end
  end
  rex.action{ name = "activity_processes", title = "Process snapshot (agents)",
    description = "The pane's process tree, or the busiest processes on its machine, as JSON",
    args = { scope = "string?", limit = "integer?" }, run = call("processes") }
  rex.action{ name = "activity_ports", title = "Listening ports (agents)",
    description = "TCP and UDP listeners on the pane's machine as JSON", args = { port = "integer?" }, run = call("ports") }
  rex.action{ name = "activity_signal", title = "Signal a process (agents)",
    description = "Send TERM, INT, HUP, QUIT, KILL, STOP or CONT to one of your processes; needs confirm=true",
    args = { pid = "integer", signal = "string?", confirm = "boolean?" }, run = call("signal") }
end

return M
