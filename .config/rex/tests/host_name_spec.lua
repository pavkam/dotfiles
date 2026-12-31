-- The name of another Rex host in the badges of a bundled viewer.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("The name of a Rex host", function()
  local ui, host, app, saved, jobs, asked, waited, clock, tell

  before_each(function()
    saved = { rex = rawget(_G, "rex"), ui = rawget(_G, "ui") }
    ui = dofile(root .. "/lib/ui.lua")
    ui.remote = true
    ui.set_motion(false)
    jobs, asked, waited, clock, tell = {}, 0, 0, math.ceil(os.clock()), nil
    host = { json = json, session_id = "s", block_id = "viewer", args = {}, block = { call = function() end },
      session = {}, call = function() return {} end }
    host.exec = setmetatable({ start = function(argv)
      local job = {}
      function job:running() return not self.result and not self.killed end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      if argv[1] == "hostname" then
        asked = asked + 1
        jobs[#jobs + 1] = job
        job.result = tell
      end
      return job
    end }, { __call = function(_, argv)
      if argv[1] == "hostname" then waited = waited + 1 end
      return { ok = false, stdout = "", stderr = "" }
    end })
  end)
  after_each(function() _G.rex, _G.ui = saved.rex, saved.ui end)

  local function launch(plugin)
    local facade = setmetatable({}, { __index = ui })
    function facade.plugin_dir() return root .. "/plugins/" .. plugin .. "/" end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app.run() end
      return app
    end
    _G.rex, _G.ui = host, facade
    assert(loadfile(root .. "/plugins/" .. plugin .. "/viewer.lua"))()
  end
  local function poll(seconds)
    clock = clock + (seconds or 0)
    for _ = 1, 3 do app:poll_work(clock) end
  end
  local function screen(w, h)
    local lines = app:frame(w or 100, h or 24)
    for i, line in ipairs(lines) do
      lines[i] = line:gsub("\27%[[%d;:]*m", "")
      assert.is_true(ui.width(lines[i]) <= (w or 100), lines[i])
    end
    return table.concat(lines, "\n")
  end
  local function has(text, w, h)
    local shown = screen(w, h)
    assert(shown:find(text, 1, true), "No " .. text .. " in\n" .. shown)
  end
  local found, failed = { ok = true, stdout = "devbox.lan\n" }, { ok = false, stdout = "", stderr = "gone" }

  for _, plugin in ipairs({ "agent_usage", "mesh" }) do
    describe("in " .. plugin, function()
      before_each(function() launch(plugin) end)

      it("comes after the first frame and holds nothing up", function()
        assert.equal(0, asked)
        has("Rex → Rex host")
        assert.equal(0, asked, "A frame starts nothing")
        poll()
        assert.equal(1, asked)
        has("Rex → Rex host")
        jobs[1].result = found
        poll()
        has("Rex → devbox")
        for _ = 1, 20 do poll(60) screen(60, 10) end
        assert.equal(1, asked)
        assert.equal(0, waited)
      end)

      it("is asked for again after a failure, less and less often", function()
        tell = failed
        screen()
        poll()
        has("Rex → Rex host")
        local times = {}
        for second = 5, 1800, 5 do
          local before = asked
          poll(5)
          if second % 60 == 0 then screen(60, 10) end
          assert.is_true(asked - before <= 1)
          if asked > before then times[#times + 1] = second end
        end
        assert.is_true(#times >= 3 and #times <= 15, #times .. " times")
        assert.is_true(times[1] >= 5)
        assert.is_true(times[3] - times[2] > times[2] - times[1])
        tell = found
        poll(400)
        has("Rex → devbox")
        assert.equal(0, waited)
      end)

      it("fits panes of every size", function()
        for _, name in ipairs({ failed, found }) do
          tell = name
          for w = 20, 120, 20 do for h = 2, 20, 6 do screen(w, h) poll(10) end end
        end
        screen(100, 24)
        poll(400)
        has("Rex → devbox", 46, 12)
      end)
    end)
  end

  it("is \"Local\" without a command on this machine", function()
    ui.remote = nil
    for _, plugin in ipairs({ "agent_usage", "mesh" }) do
      launch(plugin)
      has("Local")
      poll()
      assert.is_nil(screen():find("Rex host", 1, true))
    end
    assert.equal(0, asked + waited)
  end)

  it("never holds up code outside a frame", function()
    assert.equal("Rex host", ui.host.here().label)
    assert.equal("rex", ui.host.here().id)
    assert.equal("rex", ui.host.route(ui.host.remote_place("box"), 90, { icons = false })[1].mode)
    assert.equal(0, asked + waited)
  end)

  it("is read by a script that waits, and a failure does not stay", function()
    local real, now, answer, runs = os.clock, os.clock(), failed, 0
    local script = { exec = function() runs = runs + 1 return answer end }
    rawset(os, "clock", function() return now end)
    local ok, problem = pcall(function()
      for _ = 1, 20 do assert.equal("Rex host", ui.host.local_name(script)) end
      assert.equal(1, runs)
      now, answer = now + 31, found
      assert.equal("devbox", ui.host.local_name(script))
      assert.equal("devbox", ui.host.here().label)
      answer = failed
      assert.equal("devbox", ui.host.local_name(script))
      assert.equal(2, runs)
    end)
    rawset(os, "clock", real)
    assert(ok, problem)
  end)
end)
