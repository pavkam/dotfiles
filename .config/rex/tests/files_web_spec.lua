-- Opening the web page of an issue or a review from its details, with the real
-- viewer and a Rex that answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("The web page of a hosted item", function()
  local ui, app, jobs, old_rex, old_ui

  local function opened()
    for _ = 1, 4 do app:poll_work() end
    local open = {}
    for _, job in ipairs(jobs) do if job.argv[2] == "open" then open[#open + 1] = job end end
    return open
  end
  local function answer(result)
    local open = opened()
    open[#open].result = result
    open[#open].done = true
    opened()
  end
  local function shows(text)
    local rows = app:frame(100, 20)
    for i = 1, 20 do rows[i] = (rows[i] or ""):gsub("\27%[[%d;]*m", "") end
    local screen = table.concat(rows, "\n")
    assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
  end

  before_each(function()
    old_rex, old_ui = rawget(_G, "rex"), rawget(_G, "ui")
    jobs = {}
    _G.rex = { block_id = "viewer", session_id = "session",
      args = { path = "/r", icons = false, ui_path = root .. "/lib/ui.lua",
        project = { provider = "GitHub", host = "example.com", path = "group/repo" },
        hosted_item = { kind = "issue", id = "issue:3", number = 3, title = "Search", state = "opened",
          url = "https://example.com/3" } },
      exec = setmetatable({ start = function(argv)
        local job = { argv = argv }
        function job:running() return not self.done end
        function job:wait() return self.result end
        function job:kill() self.done = true end
        jobs[#jobs + 1] = job
        return job
      end }, { __call = function(_, argv) error("This would block the viewer: " .. table.concat(argv, " "), 0) end }),
      json = { encode = function() return "{}" end, decode = function() return {} end },
      block = { call = function() end }, session = {} }
    ui = dofile(root .. "/lib/ui.lua")
    _G.ui = ui
    ui.set_motion(false)
    local preferences, build = ui.preferences, ui.app
    ui.preferences = function(plugin) return preferences(plugin, false) end
    ui.app = function(opts)
      local page = build(opts)
      page.run = function(self) return self end
      return page
    end
    app = assert(loadfile(root .. "/plugins/files/browser.lua"))()
    app:frame(100, 20)
  end)
  after_each(function() _G.rex, _G.ui = old_rex, old_ui end)

  it("opens in the background, once for several presses, and a closing viewer waits", function()
    app:handle("web")
    app:handle("web")
    assert.equal(1, #opened())
    assert.same({ "rex", "open", "https://example.com/3" }, opened()[1].argv)
    assert.is_true(ui.saving(app))
    app:handle("web")
    assert.equal(1, #opened())
    answer{ ok = true, code = 0 }
    assert.is_false(ui.saving(app))
    app:handle("web")
    assert.equal(2, #opened())
  end)

  it("says that it failed, or that nobody knows, and never opens it again by itself", function()
    app:handle("web")
    answer{ ok = false, code = 1, stderr = "No browser" }
    shows("Cannot open the web page")
    app:handle("web")
    answer{ ok = false, timed_out = true }
    shows("Could not confirm that the web page opened")
    assert.equal(2, #opened())
  end)
end)
