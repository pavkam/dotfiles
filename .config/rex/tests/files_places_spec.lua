-- Bookmarks of Files, and the command that keeps them, which answers when told to.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local commander = assert(loadfile(root .. "/plugins/files/commander.lua"))()
local store = assert(loadfile(root .. "/plugins/files/places.lua"))()

describe("Files bookmarks", function()
  local app, panel, jobs, saved, old_rex, motion

  local function page() return app.pages[#app.pages] or app end
  local function draw()
    local out = app:frame(80, 20)
    for i = 1, 20 do out[i] = (out[i] or ""):gsub("\27%[[%d;:]*m", "") end
    return table.concat(out, "\n")
  end
  local function shows(text)
    local screen = draw()
    assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
  end
  local function poll() for _ = 1, 4 do app:poll_work(os.clock()) end end
  -- What runs now, as "read", "save /a" and so on.
  local function running()
    poll()
    local names = {}
    for _, job in ipairs(jobs) do if not job.result and not job.killed then names[#names + 1] = job.name end end
    return table.concat(names, ", ")
  end
  -- Ends what runs. A change happens unless the answer says that it was refused.
  local function answer(result)
    poll()
    for _, job in ipairs(jobs) do
      if not job.result and not job.killed then
        local verb, path = job.name:match("^(%a+) ?(.*)$")
        if verb == "save" and not (result and result.code == 1) then saved[path] = true end
        if verb == "forget" and not (result and result.code == 1) then saved[path] = nil end
        local lines = {}
        for address in pairs(saved) do lines[#lines + 1] = address .. "\n" end
        table.sort(lines)
        job.result = result or { ok = true, code = 0, stdout = table.concat(lines), stderr = "" }
        poll()
        return
      end
    end
    error("Nothing runs")
  end
  local function names()
    local out = {}
    for _, item in ipairs(page().focus.items) do out[#out + 1] = item.label end
    return table.concat(out, " ")
  end

  before_each(function()
    old_rex, motion = rawget(_G, "rex"), ui.motion_enabled()
    ui.set_motion(false)
    jobs, saved = {}, { ["/b"] = true }
    local host = { exec = setmetatable({ start = function(argv)
      local job = { name = argv[1] }
      function job:running() return not self.result and not self.killed end
      function job:kill() self.killed = true end
      function job:wait() return self.result end
      jobs[#jobs + 1] = job
      return job
    end }, { __call = function() error("This would block the viewer", 0) end }) }
    _G.rex = host
    local fs = {
      format = function(loc) return loc.path end,
      parse = function(text) return { path = text } end,
      list = function(loc) return {}, nil, loc end,
      -- As the one in location.lua: a third value says that nobody knows.
      backend_run = function(_, args, _, exec)
        local name = args[2] == "read" and "read" or args[5] .. " " .. args[4]
        local result = exec({ name })
        if result.ok then return result.stdout end
        return nil, result.stderr, result.timed_out
      end,
    }
    app, panel = commander.new(ui, fs, {}, { start = { path = "/a" }, icons = false, places = store.new(fs),
      preferences = ui.preferences("files", false), transfer_ui = {}, host = host })
    poll()
    app:handle("hotlist")
  end)
  after_each(function()
    _G.rex = old_rex
    ui.set_motion(motion)
  end)

  it("open before they were read, and closing stops the read", function()
    shows("Loading…")
    assert.equal("read", running())
    app:handle("quit")
    assert.equal("", running())
    assert.is_true(jobs[1].killed)
    app:handle("hotlist")
    answer()
    assert.equal("/b", names())
    app:handle("quit")
    app:handle("hotlist")
    -- What was known shows, and another pane may have changed it.
    assert.equal("/b", names())
    assert.equal("read", running())
  end)

  it("show a change when it is saved, and select the new one", function()
    answer()
    app:handle("add")
    assert.equal("save /a", running())
    assert.equal("/b", names())
    answer()
    assert.equal("read", running())
    answer()
    assert.equal("/a /b", names())
    assert.equal("/a", page().focus:current().label)
    app:handle("add")
    answer()
    shows("Already in the hotlist")
  end)

  it("change in the order of the keys, and an older read does not undo that", function()
    answer()
    app:handle("add")
    app:handle("forget")
    assert.equal("save /a", running())
    answer()
    assert.truthy(running():find("forget /b", 1, true))
    while running() ~= "" do answer() end
    assert.equal("/a", names())
    assert.equal(1, #page().focus.items)
  end)

  it("keep everything when a change is refused", function()
    answer()
    app:handle("add")
    answer{ ok = false, code = 1, stderr = "Disk full" }
    shows("Disk full")
    answer()
    assert.equal("/b", names())
  end)

  it("say when the answer was lost, show what is saved and send nothing again", function()
    answer()
    app:handle("add")
    answer{ ok = false, timed_out = true, stderr = "Timed out" }
    shows("Could not confirm the change")
    answer()
    assert.equal("/a /b", names())
    assert.equal("", running())
    local writes = 0
    for _, job in ipairs(jobs) do if job.name == "save /a" then writes = writes + 1 end end
    assert.equal(1, writes)
  end)

  it("are saved although the dialog or the viewer closes", function()
    answer()
    app:handle("add")
    assert.equal("save /a", running())
    app:handle("quit")
    assert.equal(app, page())
    assert.equal("save /a", running())
    assert.is_true(ui.saving(app))
    answer()
    assert.is_true(saved["/a"])
    assert.is_false(ui.saving(app))
  end)

  it("tell the page beneath when a change fails after the dialog was closed", function()
    answer()
    app:handle("add")
    poll()
    app:handle("quit")
    answer{ ok = false, code = 1, stderr = "Disk full" }
    shows("Disk full")
    assert.equal("/a", panel.loc.path)
  end)
end)
