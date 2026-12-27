-- Mesh must never deliver a previous registration's message to the new occupant.
local tasks = require("tests.support.tasks")
local json = require("tests.support.json")

local function client(app, change)
  local steps, actions = {}, {}
  local block = { block_id = "block:t", session_id = "s" }
  local owner = { pid = 42, name = "agent" }
  local foreground, input = owner, change == "draft" and "unfinished" or ""
  local prompt = app == "codex" and "› " or "❯ "
  local host = { block = {}, json = json, bind = function() end }
  function host.action(spec) actions[spec.name] = spec end
  function host.call(method, args)
    if method == "session.list" then return { sessions = { { session_id = "s" } } } end
    if method == "session.list_blocks" then return { blocks = { block } } end
    if method == "block.event" then
      steps[#steps + 1] = args.event.type
      input = args.event.payload.text
      return true
    end
  end
  function host.exec()
    error("Mesh must not consult the board for a thread")
  end
  function host.block.call(_, method, args)
    if method == "program_status" then
      return { records = { { app = app, state = "idle", owner = owner } } }
    elseif method == "process" then
      return { foreground = foreground }
    elseif method == "format" then
      if change == "before paste" or (change == "before enter" and input ~= "") then
        foreground = { pid = 43, name = "sh" }
      end
      return { content = prompt .. input .. "\n────────\n" }
    elseif method == "write" then
      steps[#steps + 1] = args.data
      return true
    end
  end
  function host.sleep(seconds)
    steps[#steps + 1] = seconds
  end
  if change == "shell" then foreground = { pid = 1, name = "sh" } end
  _G.rex = host
  local sidebar = { terminal = "terminal", source = function() return block end }
  dofile(tasks.plugin .. "/init.lua").setup({ root = tasks.plugin, ui = {}, sidebar = sidebar, key = "ctrl+t" })
  return function(expected_app, pid, id)
    local result = actions.mesh_message.run(block, { message = "Ready", expected_block = id or block.block_id,
      expected_app = expected_app or app, expected_pid = pid or 42 })
    return { result.status, steps }
  end
end

describe("Mesh delivery", function()
  local saved
  before_each(function() saved = _G.rex end)
  after_each(function() _G.rex = saved end)

  it("binds the request to the registered block, application and PID", function()
    local deliver = client("codex")
    assert.has_error(function() deliver(nil, nil, "block:elsewhere") end, "Mesh target changed")
    assert.are.same({ "failed", {} }, deliver("claude-code"))
    assert.are.same({ "failed", {} }, deliver("codex", 43))
    assert.are.same({ "failed", {} }, client("codex", "shell")())
  end)

  it("checks the live foreground after reading the draft and before Enter", function()
    for _, app in ipairs({ "claude-code", "codex" }) do
      assert.are.same({ "held", {} }, client(app, "draft")())
      assert.are.same({ "failed", {} }, client(app, "before paste")())
      assert.are.same({ "failed", { "paste", 1 } }, client(app, "before enter")())
      assert.are.same({ "delivered", { "paste", 1, "\r" } }, client(app)())
    end
  end)
end)
