-- A pane that a viewer opened: its toggle, and how the viewer learns that it closed.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")
local json = require("tests.support.json")

describe("a pane toggle", function()
  local clock, jobs, host, app, panes, closed, opened
  before_each(function()
    clock, jobs, panes, closed, opened = math.ceil(os.clock()), {}, { "viewer" }, {}, 0
    host = { block_id = "viewer", session_id = "s", json = json, exec = {},
      session = { list_blocks = function() error("A blocking call") end } }
    function host.call(method, args)
      assert.equal("block.close", method)
      closed[#closed + 1] = args.block_id
      return {}
    end
    function host.exec.start(argv)
      local job = { argv = argv }
      function job:running() return not self.result end
      function job:kill() self.result = { ok = false, code = -1, stdout = "", stderr = "" } end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end
    app = ui.app{ body = ui.label{ text = "Board" }, host = host }
  end)
  local function pass(seconds)
    for _ = 1, 3 do
      clock = clock + (seconds or 0.1)
      app:poll_work(clock)
    end
    return (table.concat((app:frame(60, 8)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function answer(job)
    local blocks = {}
    for i, id in ipairs(panes) do blocks[i] = { block_id = id } end
    job.result = { ok = true, code = 0, stdout = json.encode{ blocks = blocks }, stderr = "" }
  end
  local function reply()
    for _, job in ipairs(jobs) do if job:running() then answer(job) end end
    return pass()
  end
  local function fail()
    for _, job in ipairs(jobs) do
      if job:running() then job.result = { ok = false, code = 1, stdout = "", stderr = "Rex is busy" } end
    end
    return pass()
  end
  local function toggle(on_closed)
    local control = ui.pane_toggle(host, function()
      opened = opened + 1
      panes[#panes + 1] = "child" .. opened
      return "child" .. opened
    end)
    control:watch(app, on_closed)
    return control
  end

  it("reads nothing without an open pane, and the watch is no work", function()
    local control = toggle()
    pass(10)
    assert.equal(0, #jobs)
    assert.is_true(control:switch(app))
    pass(1)
    assert.is_true(#jobs > 0)
    assert.falsy(app:working(clock + 5))
    reply()
    assert.equal("child1", control.id)
  end)

  it("learns that the pane was closed, and then stops reading", function()
    local gone = 0
    local control = toggle(function() gone = gone + 1 end)
    control:switch(app)
    pass()
    reply()
    panes = { "viewer" }
    pass(3)
    reply()
    assert.is_nil(control.id)
    assert.equal(1, gone)
    local count = #jobs
    pass(20)
    assert.equal(count, #jobs)
  end)

  it("doesn't take a list from before the pane for a closed one", function()
    local first, second = toggle(), toggle()
    first:switch(app)
    pass()
    local old = jobs[#jobs]
    answer(old) -- it was read before the second pane
    second:switch(app)
    pass()
    assert.equal("child2", second.id)
    pass(3)
    reply()
    assert.equal("child1", first.id)
    assert.equal("child2", second.id)
  end)

  it("keeps the pane when the check fails", function()
    local gone = 0
    local control = toggle(function() gone = gone + 1 end)
    control:switch(app)
    pass()
    fail()
    assert.equal("child1", control.id)
    assert.equal(0, gone)
    control:switch(app)
    pass()
    local text = fail()
    assert.truthy(text:find("Rex is busy", 1, true), text)
    assert.equal("child1", control.id)
    assert.same({}, closed)
    assert.equal(1, opened)
  end)

  it("closes its pane, or opens another when that one was closed elsewhere", function()
    local control = toggle()
    control:switch(app)
    pass()
    reply()
    control:switch(app)
    control:switch(app) -- a second key while it looks
    pass()
    reply()
    assert.same({ "child1" }, closed)
    assert.is_nil(control.id)
    assert.equal(1, opened)
    control:switch(app)
    pass()
    reply()
    panes = { "viewer" }
    control:switch(app)
    pass()
    reply()
    assert.equal("child3", control.id)
    assert.same({ "child1" }, closed)
  end)

  it("says so when the pane it opens instead can't open", function()
    local room = true
    local control = ui.pane_toggle(host, function()
      if not room then return nil, "No room for a pane" end
      return "child1"
    end)
    control:watch(app)
    control:switch(app)
    pass()
    room = false -- and the list doesn't have child1: it was closed elsewhere
    control:switch(app)
    pass()
    local text = reply()
    assert.truthy(text:find("No room for a pane", 1, true), text)
    assert.is_nil(control.id)
    assert.same({}, closed)
  end)

  it("only closes with close, also when the pane is gone already", function()
    local control = toggle()
    control:close(app)
    pass()
    assert.equal(0, #jobs)
    control:switch(app)
    pass()
    reply()
    panes = { "viewer" }
    control:close(app)
    pass()
    reply()
    assert.is_nil(control.id)
    assert.equal(1, opened)
    assert.same({}, closed)
  end)

  it("shares one read between the toggles of a page", function()
    local first, second = toggle(), toggle()
    first:switch(app)
    second:switch(app)
    pass()
    reply()
    local count = #jobs
    pass(1)
    assert.is_true(#jobs - count <= 1)
  end)
end)
