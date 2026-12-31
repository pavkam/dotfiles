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

  describe("of Notes", function()
    local stores, broken
    local function note(id, text) return { id = id, text = text, created_at = 1, updated_at = 1 } end
    before_each(function()
      stores = { folder = { note("f1", "word old") }, home = { note("h1", "word home") } }
      broken = {}
      function step(argv)
        if argv[3] ~= "notes" then return "other" end
        return argv[#argv - 1]:find("/one", 1, true) and "folder" or "home"
      end
      function reply(job)
        local notes = stores[job.step]
        if not notes then return { ok = false, code = 1, stdout = "", stderr = "" } end
        if broken[job.step] then return { ok = false, code = 255, stdout = "", stderr = broken[job.step] } end
        return { ok = true, code = 0, stderr = "", stdout = json.encode{ path = "/" .. job.step .. "/notes.json",
          git = "ignored", revision = "1", text = json.encode(notes) } }
      end
    end)
    local function notes()
      local page = launch("notes", { work_block = "work", directory = "/one" })
      pass(page)
      return page
    end
    local function listed(page)
      local out = {}
      for i, item in ipairs(page.focus.items) do out[i] = item.text end
      return table.concat(out, ", ")
    end

    it("never puts an older text back over a newer one", function()
      local page = notes()
      assert.equal("word old, word home", listed(page))
      held.folder = true
      search(page, "word")
      pass(page, 1)
      -- The far side has read the old text. Its answer takes a while.
      for _, job in ipairs(open_jobs("folder")) do job.reply = reply(job) end
      local slow = open_jobs("folder")
      stores.folder = { note("f1", "word new") }
      held.folder = nil
      pass(page, 4, 4)
      local newer = listed(page):find("word new", 1, true) ~= nil
      for _, job in ipairs(slow) do if not job.killed then answer(job) end end
      for _ = 1, 4 do
        pass(page, 1)
        local now = listed(page):find("word new", 1, true) ~= nil
        assert.is_true(now or not newer, "The older text is back")
        newer = now
      end
      pass(page, 4, 4)
      assert.equal("word new, word home", listed(page))
      assert.equal("word new, word home", found(page, "text"))
    end)

    it("shows the matches of one store while another is slow", function()
      local page = notes()
      held.home, held.folder = true, true
      search(page, "word")
      pass(page, 1)
      for _, job in ipairs(open_jobs("folder")) do answer(job) end
      pass(page, 2)
      assert.is_truthy(found(page, "text"):find("word old", 1, true), "Home holds back the matches of Folder")
    end)

    it("shows the matches with the reason when one store fails", function()
      local page = notes()
      broken.home = "home is away"
      search(page, "word")
      local text = pass(page, 6)
      assert.is_truthy(found(page, "text"):find("word old", 1, true))
      assert.is_truthy(text:find("home is away", 1, true), "Nothing says that Home failed")
    end)

    it("reads each store at most once while a word is typed", function()
      local page = notes()
      local before = count("folder", "home")
      search(page, "w")
      for _, letter in ipairs({ "o", "r", "d" }) do
        page:poll_work(clock)
        page:handle("text", letter)
        page:poll_source(assert(page.source.due))
      end
      pass(page, 2)
      assert.equal("word old, word home", found(page, "text"))
      assert.is_true(count("folder", "home") - before <= 2, count("folder", "home") - before .. " reads")
    end)

    it("follows the list, and keeps the text and the chosen note", function()
      local page = notes()
      search(page, "word")
      pass(page)
      page:handle("down")
      assert.equal("h1", page.source:current().id)
      stores.folder = { note("f1", "word old"), note("f2", "word added"), note("f3", "something else") }
      pass(page, 4, 4)
      assert.equal("word old, word added, word home", found(page, "text"))
      assert.equal("h1", page.source:current().id)
      assert.equal("word", page.source.field.value)
    end)
  end)

  describe("of Activity", function()
    local forwards, listeners, processes
    local function forward(id, port)
      return { block_id = id, state = "active", direction = "local", client_label = "laptop",
        listen = "127.0.0.1:" .. port, connect = "127.0.0.1:8000", connections = 0 }
    end
    before_each(function()
      forwards, listeners = { forward("old", 9000) }, "tcp LISTEN 0 1 0.0.0.0:8000 *:*\n"
      processes = { "100 1 2.1", "110 100 9.0" }
      function step(argv)
        if argv[1] == "rex" and argv[2] == "forward" then return "forwards" end
        return table.concat(argv, " "):match("activity (%l+)") or argv[1]
      end
      function reply(job)
        local out = ""
        if job.step == "forwards" then out = json.encode{ forwards = forwards }
        elseif job.step == "ports" then
          out = "@@ss\n" .. listeners .. "@@forwards\n" .. json.encode{ forwards = forwards } .. "\n"
        elseif job.step == "pass" then
          for i, row in ipairs(processes) do
            local name = i == 1 and "root" or "python3"
            out = out .. row .. " 4096 501 S 00:01 Mon Feb  1 01:02:03 2021 " .. name .. "\n"
          end
          out = out .. "\n@@args\n\n@@files\n\n@@metrics\n\n@@root\n100\n@@uid\n501\n"
        elseif job.step == "sample" then out = "@@unsupported\nFixture\n"
        elseif job.step == "id" then out = "501\n" end
        return { ok = true, code = 0, stdout = out, stderr = "" }
      end
    end)
    local function tab(name)
      launch("activity", { source_block = "work", interval = 2 })
      for _ = 1, name == "Ports" and 2 or 1 do current():handle("tab") end
      local page = current()
      pass(page, 8, 1)
      return page
    end
    local function mapped(page)
      local out = {}
      for i, row in ipairs(page.focus.items) do out[i] = row.mapping and tostring(row.mapping.port) or "none" end
      return table.concat(out, ", ")
    end

    it("keeps the newer mapping when a result is opened later", function()
      local page = tab("Ports")
      search(page, "8000")
      pass(page)
      assert.equal("0.0.0.0:8000", found(page, "address"))
      forwards = { forward("newer", 9005) }
      pass(page, 12, 5)
      assert.equal("9005", mapped(page))
      page:handle("open")
      assert.equal("9005", mapped(page))
      pass(page)
      assert.equal("9005", mapped(page))
    end)

    it("opens no form for a listener that is gone", function()
      local page = tab("Ports")
      search(page, "8000")
      pass(page)
      forwards, listeners = {}, ""
      pass(page, 12, 5)
      page:handle("open")
      assert.is_nil(page.focus.cell_editor)
      assert.equal(0, #page.focus.items)
    end)

    it("refreshes the list on Ctrl+R, and keeps the matches meanwhile", function()
      local page = tab("Ports")
      search(page, "8000")
      pass(page)
      local before = count("ports")
      held.ports = true
      page:handle("refresh")
      page:handle("refresh")
      pass(page, 2)
      assert.equal(1, count("ports") - before)
      assert.equal("0.0.0.0:8000", page.source:selection_value())
      for _, job in ipairs(open_jobs("ports")) do
        job.reply = { ok = false, code = 1, stdout = "", stderr = "ss is away" }
        answer(job)
      end
      local text = pass(page, 2)
      assert.is_truthy(text:find("ss is away", 1, true), text)
      assert.equal("0.0.0.0:8000", page.source:selection_value())
    end)

    it("scans the ports at most once for a search", function()
      local page = tab("Ports")
      local before = count("ports", "forwards")
      search(page, "8000")
      pass(page)
      assert.equal("0.0.0.0:8000", found(page, "address"))
      assert.is_true(count("ports", "forwards") - before <= 1, count("ports", "forwards") - before .. " scans")
    end)

    it("shows new processes in open results and drops those that ended", function()
      local page = tab("Processes")
      search(page, "python")
      pass(page)
      assert.equal("110", found(page, "pid"))
      processes = { "100 1 2.1", "120 100 9.0" }
      pass(page, 12, 1)
      assert.equal("120", found(page, "pid"))
      processes = { "100 1 2.1" }
      pass(page, 12, 1)
      assert.equal("", found(page, "pid"))
      page:handle("open")
      assert.equal(0, #splits)
    end)

    it("does not take the row that moved into the place of the chosen one", function()
      local page = tab("Processes")
      processes = { "100 1 2.1", "110 100 9.0", "120 100 9.0" }
      search(page, "python")
      pass(page, 12, 1)
      assert.equal("110, 120", found(page, "pid"))
      processes = { "100 1 2.1", "120 100 9.0" }
      pass(page, 12, 1)
      page:handle("open")
      assert.equal(0, #splits)
      assert.is_truthy(pass(page, 1):find("Process is no longer running", 1, true))
      page:handle("open")
      assert.equal(1, #splits)
      assert.is_truthy(json.encode(splits[1]):find("120 Mon Feb", 1, true))
    end)

    it("takes a PID that is used again for another process", function()
      local page = tab("Processes")
      search(page, "python")
      pass(page)
      local reply_before = reply
      reply = function(job)
        local result = reply_before(job)
        result.stdout = result.stdout:gsub("(\n110 [^\n]*)01:02:03", "%102:02:02")
        return result
      end
      pass(page, 12, 1)
      assert.equal("110", found(page, "pid"))
      page:handle("open")
      assert.equal(0, #splits)
    end)

    it("hands the details the process that was chosen, also when it has just ended", function()
      local page = tab("Processes")
      search(page, "python")
      pass(page)
      processes = { "100 1 2.1" }
      page:handle("open")
      -- The details compare the identity with their own first pass.
      assert.is_truthy(json.encode(splits[1]):find("110 Mon Feb  1 01:02:03 2021 python3", 1, true))
    end)
  end)

  it("leaves the divider still once its read has ended under a dialog", function()
    local list = ui.list{ items = { { id = "row", label = "row" } } }
    list.source_search = { title = "Rows", open = function() end, fetch = function(exec)
      return exec({ "find" }, { timeout = 5 }) and { items = {} }
    end }
    function step() return "find" end
    function reply() return { ok = true, code = 0, stdout = "", stderr = "" } end
    local page = ui.app{ body = list, focus = list, search = list, host = host }
    held.find = true
    page:frame(60, 10)
    search(page, "row")
    page:poll_work(page.source.due or clock)
    assert.is_true(page:working(clock))
    page:confirm({ "Sure?" }, function() end)
    assert.is_true(page:working(clock))
    answer(open_jobs("find")[1])
    page:poll_work(clock)
    assert.is_false(page:working(clock), "The divider still moves")
  end)
end)
