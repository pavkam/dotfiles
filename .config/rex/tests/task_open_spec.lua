-- Toggle Agent Tasks (init.lua show_board) against a fake Rex client.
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
      fake.execs[#fake.execs + 1] = argv
      -- The store is the backend: python3 <backend> tasks <args…>.
      if argv[3] == "tasks" and argv[4] == "--resolve" then
        return { ok = true, stdout = json.encode({ repository = "/work/repo", key = "resolvedkey" }) }
      end
      return { ok = false, stderr = "unexpected exec" }
    end,
    session = {
      list_blocks = function() return { blocks = { pane } } end,
      view = function() return { windows = {
        { layers = { { kind = "tiled", layout = { block_id = "block:other" }, blocks = {} } } },
        { layers = { { kind = "tiled", layout = layout, blocks = { pane } } } },
      } } end,
      new_split = function(spec) fake.splits[#fake.splits + 1] = spec; return { block_ids = { "block:viewer" } } end,
    },
    block = { call = function(_, method)
      if method == "list_dir" then return { status = "ok", path = "/work/repo/src" } end
      if method == "program_status" then return { records = {} } end
    end },
    call = function() return {} end,
  }
  local ui = {
    command = function(viewer, args, remote) return { viewer = viewer, args = args, remote = remote } end,
    host = { where = function() return { kind = "local" } end },
    pane_name = function() return "agent" end,
  }
  _G.rex = rex
  assert(loadfile(root .. "/lib/ui/split.lua"))(ui)
  local sidebar = dofile(root .. "/lib/sidebar.lua")
  dofile(tasks.plugin .. "/init.lua").setup({ ui = ui, sidebar = sidebar, root = tasks.plugin, key = "ctrl+t" })
  function fake.toggle(ctx) return fake.actions.open_tasks.run(ctx, {}) end
  function fake.resolved()
    for _, argv in ipairs(fake.execs) do if argv[1] == "python3" and argv[4] == "--resolve" then return true end end
    return false
  end
  return fake
end

describe("Toggle Agent Tasks", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  it("resolves the board on this machine for a local pane", function()
    local fake = client({ block_id = "block:pane" })
    fake.toggle({ session_id = "session:1", block_id = "block:pane" })
    assert.is_true(fake.resolved())
    local split = fake.splits[1]
    assert.are.equal("block:pane", split.anchor_id)
    assert.are.equal("after", split.side)
    local command = split.layout.block.options.command
    assert.is_nil(command.remote)
    assert.are.equal("/work/repo", command.args.repository)
    assert.is_nil(command.args.lua)
    assert.is_nil(command.args.store)
    assert.are.equal("/work/repo", split.layout.block.options.cwd)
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
