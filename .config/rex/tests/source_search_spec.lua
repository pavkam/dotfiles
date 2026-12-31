-- Searches in Notes, Processes and Ports follow the rows that their lists load.
-- The viewers are the real ones. Every command is answered by the spec.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."

describe("A search in a loaded list", function()
  local ui, host, jobs, clock, current, old_rex, old_ui, splits

  -- step names a command, reply(job) answers it. A held job waits for answer().
  local step, reply
  local held
  local function answer(job) job.result = job.reply or reply(job) end
  local function open_jobs(name)
    local out = {}
    for _, job in ipairs(jobs) do
      if job.step == name and not job.result and not job.killed then out[#out + 1] = job end
    end
    return out
  end
  local function count(...)
    local n = 0
    for _, name in ipairs({ ... }) do
      for _, job in ipairs(jobs) do if job.step == name then n = n + 1 end end
    end
    return n
  end

  before_each(function()
    old_rex, old_ui = rawget(_G, "rex"), rawget(_G, "ui")
    jobs, held, splits, clock, current = {}, {}, {}, math.ceil(os.clock()), nil
    package.loaded["dot.backend"] = nil
    require("dot.backend").locate = function() return root .. "/backend" end
    ui = dofile(root .. "/lib/ui.lua")
    ui.pane_hidden = function() return false end
    ui.here = function() return { known_sysname = function() return "Linux" end } end
    host = { json = json, session_id = "session:test", block_id = "viewer" }
    host.session = { list_blocks = function() return { blocks = {} } end,
      new_split = function(spec) splits[#splits + 1] = spec return {} end }
    host.call = function() return {} end
    host.block = { call = function(_, method)
      if method == "process" then return { foreground = { pid = 100, name = "zsh" }, child = { pid = 100 } } end
      if method == "list_dir" then return { status = "ok", path = "/one" } end
    end }
    host.exec = setmetatable({ start = function(argv, options)
      local job = { argv = argv, options = options, step = step(argv) }
      function job:running() return not self.result and not self.killed end
      function job:wait() return self.result end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      if not held[job.step] then answer(job) end
      return job
    end }, { __call = function(_, argv)
      error("This holds up the viewer: " .. table.concat(argv, " "), 2)
    end })
    _G.rex = host
    ui.host.reset()
  end)
  after_each(function()
    _G.rex, _G.ui = old_rex, old_ui
    package.loaded["dot.backend"] = nil
  end)

  local function launch(plugin, args)
    local path = root .. "/plugins/" .. plugin .. "/"
    local source = assert(io.open(path .. "viewer.lua")):read("*a")
    local facade = setmetatable({}, { __index = ui })
    function facade.preferences(name) return ui.preferences(name, false) end
    function facade.plugin_dir() return path end
    function facade.app(opts)
      opts.host = host
      local page = ui.app(opts)
      function page:run(_, active) current = active or function() return self end end
      return page
    end
    args.icons = false
    host.args, _G.ui = args, facade
    assert((loadstring or load)("local ui, rex, io = ...\n" .. source, "@viewer.lua"))(facade, host, io)
    return current()
  end
  -- Passes of the run loop, a tenth of a second apart unless told otherwise.
  local function pass(page, times, seconds)
    for _ = 1, times or 4 do
      clock = clock + (seconds or 0.1)
      page:poll_work(clock)
      page:poll_source(clock)
    end
    return (table.concat((page:frame(100, 24)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function search(page, text)
    page:handle("text", "/")
    page:handle("insert", text)
    page:poll_source(assert(page.source.due))
  end
  local function found(page, name)
    local out = {}
    for i, row in ipairs(page.source.results.items) do out[i] = tostring(row[name]) end
    return table.concat(out, ", ")
  end

  it("leaves the divider still once its read has ended under a dialog", function()
    local list = ui.list{ items = { { id = "row", label = "row" } } }
    list.source_search = { title = "Rows", open = function() end, run = function(page, _, _, done)
      return page:read_async({ "find" }, { timeout = 5 }, function() return done({}) end, true)
    end }
    function step() return "find" end
    function reply() return { ok = true, code = 0, stdout = "", stderr = "" } end
    local page = ui.app{ body = list, focus = list, search = list, host = host }
    held.find = true
    page:frame(60, 10)
    search(page, "row")
    assert.is_true(page:working(clock))
    page:confirm({ "Sure?" }, function() end)
    assert.is_true(page:working(clock))
    answer(open_jobs("find")[1])
    assert.is_false(page:working(clock), "The divider still moves")
  end)
end)
