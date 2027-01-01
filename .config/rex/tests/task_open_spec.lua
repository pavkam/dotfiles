-- Tasks palette actions against a fake Rex client.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local json = require("tests.support.json")

local root = tasks.plugin:match("^(.*)/plugins/tasks$")

-- The calling terminal is in /work/repo/src.
local function client(layout)
  local fake = { actions = {}, execs = {}, splits = {} }
  local pane = { block_id = "block:pane", placement = "placed", window_id = "window:1",
    creator_name = "com.superlogical.terminal", label = "agent" }
  local rex = {
    json = { encode = json.encode, decode = json.decode },
    action = function(spec) fake.actions[spec.name] = spec end,
    bind = function() end,
    exec = function(argv, options)
      if fake.tracker and argv[3] == "tasks" then
        fake.request = json.decode(options.stdin)
        fake.timeout = options.timeout
        return fake.tracker()
      end
      fake.execs[#fake.execs + 1] = argv
      return { ok = false, stderr = "unexpected exec" }
    end,
    session = {
      set_block_label = function(args)
        fake.rename = args
        pane.label = args.label
        return {}
      end,
      list_blocks = function() return { blocks = fake.blocks or { pane } } end,
      focus_block = function(args) fake.focus = args.block_id return {} end,
      view = function() return { windows = {
        { layers = { { kind = "tiled", layout = { block_id = "block:other" }, blocks = {} } } },
        { layers = { { kind = "tiled", layout = layout, blocks = { pane } } } },
      } } end,
      new_split = function(spec) fake.splits[#fake.splits + 1] = spec; return { block_ids = { "block:viewer" } } end,
    },
    block = { call = function(_, method, args)
      if method == "process" then return { foreground = fake.foreground or { pid = 11, name = "zsh", cwd = "/work/repo/src" } } end
      if method == "title" then return { owner = fake.foreground, title = "agent@box:/srv/project" } end
      if method == "list_dir" then fake.listed = true return { status = "ok", path = "/work/repo/src" } end
      if method == "write" then fake.typed = args return {} end
      if method == "program_status" then return { records = fake.reports and fake.reports[args.block_id] or {} } end
    end },
    call = function(method, args)
      if method == "block.close" then fake.closed = args.block_id end
      return {}
    end,
  }
  local ui = {
    glyphs = dofile(root .. "/lib/ui.lua").glyphs,
    command = function(viewer, args, remote) return { viewer = viewer, args = args, remote = remote } end,
    pane_name = function() return "agent" end,
  }
  _G.rex = rex
  ui.display, ui.fit_head = function(value) return value end, function(value) return value end
  assert(loadfile(root .. "/lib/ui/selection.lua"))(ui)
  assert(loadfile(root .. "/lib/ui/agent.lua"))(ui)
  assert(loadfile(root .. "/lib/ui/host.lua"))(ui)
  assert(loadfile(root .. "/lib/ui/panes.lua"))(ui)
  assert(loadfile(root .. "/lib/ui/split.lua"))(ui)
  local sidebar = dofile(root .. "/lib/sidebar.lua")
  dofile(tasks.plugin .. "/init.lua").setup({ ui = ui, sidebar = sidebar, root = tasks.plugin, key = "ctrl+t" })
  fake.pane = pane
  function fake.toggle(ctx, args) return fake.actions.open_tasks.run(ctx, args or {}) end
  return fake
end

describe("Tasks palette actions", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  it("names the registering pane and distinguishes roster snapshots from live labels", function()
    local fake = client({})
    local ctx = { block_id = fake.pane.block_id }
    fake.pane.block_id, ctx.block_id = "block:12345678", "block:12345678"
    fake.blocks = { fake.pane, { block_id = "block:other", label = "agent-lead" } }
    fake.tracker = function()
      return { ok = true, stdout = json.encode({ wip = 1, lead = { block_id = ctx.block_id },
        members = { { block_id = "block:other", pane_name = "agent-old" },
          { block_id = "block:closed" }, { block_id = "block:worker@remote" } } }) }
    end
    local run = fake.actions.task_tracker.run
    local reply = run(ctx, { op = "team", project = 1, wip = 1 })
    assert.are.equal("agent-lead-12345678", fake.request.pane_name)
    assert.are.same({ block_id = ctx.block_id, label = fake.request.pane_name }, fake.rename)
    assert.are.equal(fake.rename.label, reply.lead.live_name)
    assert.are.equal("shell", reply.lead.live_program)
    assert.are.equal("agent-old", reply.members[1].pane_name)
    assert.are.equal("agent-lead", reply.members[1].live_name)
    assert.is_false(reply.members[2].in_session)
    assert.is_nil(reply.members[3].in_session)
    for _, label in ipairs({ "agent-tests", "inbox-app-dev", "inbox-app-dev-2" }) do
      fake.rename, fake.pane.label = nil, label
      run(ctx, { op = "join", project = 1 })
      assert.is_nil(fake.rename)
      assert.are.equal(label, fake.request.pane_name)
    end
    fake.pane.label = "shell"
    run(ctx, { op = "join", project = 1 })
    assert.are.equal("agent-member-12345678", fake.rename.label)
    fake.rename, fake.pane.label = nil, "shell"
    fake.tracker = function() return { ok = false, stderr = "Rejected" } end
    assert.has_error(function() run(ctx, { op = "team", project = 1, wip = 1 }) end, "Rejected")
    assert.is_nil(fake.rename)
  end)

  it("allows a full board lock wait and reports timeouts even with empty stderr", function()
    local fake = client({})
    local run = fake.actions.task_tracker.run
    local function get()
      run({ block_id = fake.pane.block_id }, { op = "get", id = 7 })
    end
    fake.tracker = function() return { ok = false, stderr = "", timed_out = true } end
    assert.has_error(get, "Task board took too long. Refresh before retrying.")
    assert.is_true(fake.timeout > 12)
    fake.tracker = function() return { ok = false, stderr = "" } end
    assert.has_error(get, "Task board unavailable")
  end)

  it("passes a picture to the board like any other write, with time to send it", function()
    local fake = client({})
    local action = fake.actions.task_tracker
    assert.are.same({ "string?", "string?", "integer?" }, { action.args.name, action.args.data, action.args.artifact })
    local ctx = { block_id = fake.pane.block_id }
    fake.tracker = function() return { ok = true, stdout = json.encode({ id = 41, kind = "image" }) } end
    action.run(ctx, { op = "attach_image", id = 8, name = "plan.png", data = "iVBORw0KGgo=", title = "Plan",
      description = "Bed plan", version = 7 })
    assert.are.same({ "attach_image", 8, "plan.png", "iVBORw0KGgo=", "Plan", "Bed plan", 7 },
      { fake.request.op, fake.request.id, fake.request.name, fake.request.data, fake.request.title,
        fake.request.description, fake.request.version })
    -- The ceiling of 28 seconds for an action does not cut a picture short.
    assert.is_true(fake.timeout > 28)
    action.run(ctx, { op = "attachment", artifact = 31, id = 8 })
    assert.are.same({ "attachment", 31, 8 }, { fake.request.op, fake.request.artifact, fake.request.id })
    assert.is_true(fake.timeout > 28)
    action.run(ctx, { op = "attach", id = 8, location = "/tmp/x" })
    assert.is_true(fake.timeout <= 28)
  end)

  it("passes the merge, compact and lane lead operations to the board like any other write", function()
    local fake = client({})
    local action = fake.actions.task_tracker
    assert.are.same({ "string?", "string?", "integer?", "boolean?", "boolean?" },
      { action.args.lead, action.args.assignee, action.args.from, action.args.join_lanes, action.args.dry_run })
    local ctx = { block_id = fake.pane.block_id }
    fake.tracker = function() return { ok = true, stdout = json.encode({ id = 2 }) } end
    action.run(ctx, { op = "merge_projects", id = 2, from = 1, version = 4, join_lanes = true })
    assert.are.same({ "merge_projects", 2, 1, 4, true },
      { fake.request.op, fake.request.id, fake.request.from, fake.request.version, fake.request.join_lanes })
    action.run(ctx, { op = "merge_lanes", id = 4, from = 3 })
    assert.are.same({ "merge_lanes", 4, 3 }, { fake.request.op, fake.request.id, fake.request.from })
    action.run(ctx, { op = "compact", id = 1, dry_run = true })
    assert.are.same({ "compact", true }, { fake.request.op, fake.request.dry_run })
    action.run(ctx, { op = "create", kind = "lane", parent = 1, title = "Beds", lead = "archon@aelita" })
    assert.are.equal("archon@aelita", fake.request.lead)
    action.run(ctx, { op = "give", id = 3, assignee = "" })
    assert.are.equal("", fake.request.assignee)
  end)

  it("groups the board and master commands under Tasks", function()
    local actions = client({ block_id = "block:pane" }).actions
    assert.are.equal("Toggle Tasks", actions.open_tasks.title)
    assert.are.equal("Tasks: Make Master", actions.task_master.title)
  end)

  it("opens from the local directory without a synchronous backend call", function()
    local fake = client({ block_id = "block:pane" })
    fake.toggle({ session_id = "session:1", block_id = "block:pane" })
    assert.are.same({}, fake.execs)
    assert.is_nil(fake.listed)
    local split = fake.splits[1]
    assert.are.equal("block:pane", split.anchor_id)
    assert.are.equal("after", split.side)
    local command = split.layout.block.options.command
    assert.is_nil(command.remote)
    assert.are.equal("/work/repo/src", command.args.directory)
    assert.is_nil(command.args.repository)
    assert.is_nil(command.args.lua)
    assert.is_nil(command.args.store)
    assert.are.equal("/work/repo/src", split.layout.block.options.cwd)
  end)

  it("focuses a matching board from a child and returns to the live child on close", function()
    local fake = client({ block_id = "block:pane" })
    local function toggle(id) return fake.toggle({ session_id = "session:1", block_id = id }) end
    toggle("block:pane")
    local status = fake.splits[1].layout.block.options.command.args.status_id
    local function block(id)
      return { block_id = id, placement = "placed", window_id = "window:1", creator_name = "com.superlogical.terminal" }
    end
    fake.blocks = { block("block:pane"), block("block:fa-ce"), block("block:child") }
    fake.foreground = { name = "rex", pid = 19 }
    fake.reports = {
      ["block:fa-ce"] = { { app = "rex-tasks", id = status, owner = { pid = 19 } } },
      ["block:child"] = { { app = "rex-tasks", id = "tasks-record/face" } },
    }
    toggle("block:child")
    assert.are.equal("block:fa-ce", fake.focus)
    assert.is_nil(fake.closed)
    toggle("block:fa-ce")
    assert.are.equal("block:fa-ce", fake.closed)
    assert.are.equal("block:child", fake.focus)
    table.remove(fake.blocks, 2)
    assert.has_error(function() toggle("block:child") end, "The parent board closed. Open Tasks from the work pane.")
    assert.are.equal(1, #fake.splits)
  end)

  it("asks for the agent's board unless the caller names a board, repository or project", function()
    local fake = client({ block_id = "block:pane" })
    local ctx = { session_id = "session:1", block_id = "block:pane" }
    for _, args in ipairs({ {}, { repository = "/work/other" }, { project = 4 }, { board = "team" } }) do fake.toggle(ctx, args) end
    local function options(i) return fake.splits[i].layout.block.options.command.args end
    assert.is_true(options(1).locate)
    for i = 2, 4 do assert.is_nil(options(i).locate) end
    fake.actions.open_decisions.run(ctx, {})
    assert.is_true(options(5).locate)
  end)

  it("opens the pickers in a new board or in the one already there", function()
    local fake = client({ block_id = "block:pane" })
    local ctx = { session_id = "session:1", block_id = "block:pane" }
    fake.actions.open_task_folder.run(ctx)
    local args = fake.splits[1].layout.block.options.command.args
    assert.are.equal("folder", args.pick)
    fake.blocks = { fake.pane, { block_id = "block:fa-ce", placement = "placed", window_id = "window:1",
      creator_name = "com.superlogical.terminal" } }
    fake.reports = { ["block:fa-ce"] = { { app = "rex-tasks", id = args.status_id, owner = { pid = 19 } } } }
    fake.actions.open_task_board.run(ctx)
    assert.are.same({ block_id = "block:fa-ce", session_id = "session:1", data = "\27OR" }, fake.typed)
    fake.foreground = { name = "rex", pid = 19 }
    fake.actions.open_task_folder.run({ session_id = "session:1", block_id = "block:fa-ce" })
    assert.are.equal("\27OR\15", fake.typed.data)
    assert.are.equal("block:fa-ce", fake.focus)
    assert.is_nil(fake.closed)
    assert.are.equal(1, #fake.splits)
  end)

  it("opens a handoff in the background until the viewer signals readiness", function()
    local fake = client({ block_id = "block:pane" })
    fake.toggle({ session_id = "session:1", block_id = "block:pane" }, { handoff = true, local_board = true })
    assert.is_false(fake.splits[1].focus)
  end)

  it("defers SSH setup and distinguishes the local override and explicit aliases", function()
    local fake = client({ block_id = "block:pane" })
    fake.foreground = { pid = 22, name = "ssh" }
    local ctx = { session_id = "session:1", block_id = "block:pane" }
    fake.toggle(ctx)
    fake.toggle(ctx, { local_board = true })
    fake.toggle(ctx, { board = string.rep("a", 64), repository = "/project" })
    assert.are.same({}, fake.execs)
    local remote = fake.splits[1].layout.block.options.command.args
    local override = fake.splits[2].layout.block.options.command.args
    local alias = fake.splits[3].layout.block.options.command.args
    assert.are.equal(22, remote.ssh.fg_pid)
    assert.are.equal("/srv/project", remote.ssh.cwd)
    assert.is_nil(override.ssh)
    assert.are_not.equal(remote.status_id, override.status_id)
    assert.is_nil(alias.ssh)
    assert.are.equal("/project", alias.repository)
    assert.matches("^tasks%-view%-h/%x+/pane/l%x+$", alias.status_id)
  end)

  it("leaves a pane on another Rex host to the viewer running there", function()
    local fake = client({ split = { split_id = "split:root", direction = "vertical" } })
    fake.toggle({ session_id = "session:1", block_id = "block:pane", server = "Mac" })
    assert.are.same({}, fake.execs, "nothing runs on the client's machine")
    local split = fake.splits[1]
    assert.are.equal("split:root", split.anchor_id)
    assert.are.equal("horizontal", split.direction)
    assert.are.equal("after", split.side)
    local command = split.layout.block.options.command
    assert.are.equal("Mac", command.remote)
    assert.are.equal("/work/repo/src", command.args.directory)
    assert.is_nil(command.args.repository)
    assert.is_nil(command.args.lua)
    assert.are.equal("block:pane", command.args.work_block)
    assert.are.equal("/work/repo/src", split.layout.block.options.cwd)
    assert.matches("^tasks%-view/local/pane/h%x+$", command.args.status_id)
  end)
end)
