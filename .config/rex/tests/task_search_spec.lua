-- The search of the Tasks board and the card that lists the boards, with a fake
-- Rex host. A test answers each command itself, so a reply can be late or fail.
-- Run with: busted (from .config/rex)
local json = require("tests.support.json")
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("Tasks", function()
  local app, host, clock, jobs, saved

  before_each(function()
    clock, jobs, saved = os.clock(), {}, _G.rex
    local project = { id = 1, kind = "project", title = "Garden", total = 0, completed = 0, effective_status = "open",
      agent = "a", block_id = "block:a", description = "" }
    host = { session_id = "s", block_id = "viewer", json = json, exec = {},
      block = { call = function() return {} end },
      session = { list_blocks = function() return { blocks = {} } end, set_block_label = function() return {} end },
      call = function() return {} end }
    function host.exec.start(argv, options)
      local job = { argv = argv, request = {} }
      function job:running() return not self.result end
      function job:kill() self.killed, self.result = true, { ok = false, stdout = "", stderr = "" } end
      function job:wait() return self.result end
      if argv[4] == "--boards" then job.kind = "boards"
      elseif options and options.stdin and options.stdin:sub(1, 1) == "{" then
        job.request = json.decode(options.stdin)
        job.kind = job.request.op
        if job.kind ~= "search" and not job.request.since then
          job.result = { ok = true, stderr = "",
            stdout = json.encode{ revision = 1, items = job.kind == "screen" and { project } or json.array() } }
        end
      end
      jobs[#jobs + 1] = job
      return job
    end
    _G.rex = host
    app = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local", repository = "/garden" })
  end)
  after_each(function() _G.rex = saved end)

  local function pass(seconds)
    for _ = 1, 4 do
      clock = clock + (seconds or 0.1)
      app:poll_work(clock)
    end
    return (table.concat((app:frame(110, 24)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function all(kind)
    local found = {}
    for _, job in ipairs(jobs) do if job.kind == kind then found[#found + 1] = job end end
    return found
  end
  local function last(kind) local found = all(kind) return assert(found[#found], "No " .. kind) end
  local function reply(job, value) job.result = { ok = true, stdout = json.encode(value), stderr = "" } end
  local function fail(job, text) job.result = { ok = false, stdout = "", stderr = text } end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function lacks(text, words) assert(not text:find(words, 1, true), words .. " in\n" .. text) end
  local function task(id, title)
    return { id = id, kind = "task", title = title, parent = 1, project = 1, status = "todo", effective_status = "todo",
      agent = "a", block_id = "block:a", description = "", version = 1 }
  end

  describe("search", function()
    before_each(function()
      pass()
      app:handle("text", "/")
      app:handle("insert", "roses")
      pass()
    end)

    it("shows tasks that the board has not loaded, page by page", function()
      local request = last("search").request
      assert.same({ "roses", "tree" }, { request.query, request.tab })
      assert.is_nil(request.hide_finished)
      assert.is_nil(request.cursor)
      reply(last("search"), { items = { task(7, "Water the roses") }, next_cursor = "7" })
      local text = pass()
      has(text, "Water the roses")
      has(text, "Load more")
      app:handle("down")
      app:handle("open")
      app:handle("open")
      pass()
      assert.equal(2, #all("search"))
      assert.equal("7", last("search").request.cursor)
      fail(last("search"), "board is busy")
      text = pass()
      has(text, "Water the roses")
      has(text, "board is busy")
      app:handle("refresh")
      pass()
      assert.equal("7", last("search").request.cursor)
      reply(last("search"), { items = { task(8, "Cut the roses") } })
      text = pass()
      has(text, "Water the roses")
      has(text, "Cut the roses")
      lacks(text, "board is busy")
    end)

    it("starts again with F7, and never shows the answer without it", function()
      local old = last("search")
      app:handle(app:binding("[18~"))
      assert.is_true(old.killed)
      pass()
      assert.equal(2, #all("search"))
      assert.is_true(last("search").request.hide_finished)
      reply(old, { items = { task(7, "Old answer") } })
      reply(last("search"), { items = { task(8, "New answer") } })
      local text = pass()
      has(text, "New answer")
      lacks(text, "Old answer")
    end)

    it("ends with Esc and with another tab", function()
      app:handle("quit")
      assert.is_true(last("search").killed)
      has(pass(), "Garden")
      app:handle("text", "/")
      app:handle("insert", "roses")
      pass()
      app:handle("tab")
      assert.is_true(last("search").killed)
      assert.is_nil(app.source)
    end)
  end)

  describe("boards card", function()
    local card
    local function board(name)
      return { repository = "/" .. name, path = "~/" .. name, name = name, projects = 1, active = true }
    end
    before_each(function()
      pass()
      app:handle("boards")
      card = app.pages[1]
      pass()
    end)

    it("starts on another board, and keeps the row that was chosen", function()
      has(pass(), "Loading")
      reply(last("boards"), { items = { board("garden"), board("kitchen"), board("cellar") } })
      has(pass(), "kitchen")
      assert.equal("kitchen", card.focus:current().name)
      card.focus:select(3)
      app:handle("refresh")
      pass()
      assert.equal(2, #all("boards"))
      reply(last("boards"), { items = { board("attic"), board("garden"), board("kitchen"), board("cellar") } })
      has(pass(), "attic")
      assert.equal("cellar", card.focus:current().name)
    end)

    it("says why there is no list, and reads it with Ctrl+R", function()
      fail(last("boards"), "store is locked")
      has(pass(), "store is locked")
      app:handle("refresh")
      pass()
      reply(last("boards"), { items = { board("kitchen") } })
      local text = pass()
      has(text, "kitchen")
      lacks(text, "locked")
      app:handle("refresh")
      pass()
      fail(last("boards"), "store is away")
      text = pass()
      has(text, "kitchen")
      has(text, "store is away")
    end)

    it("stops its read when it closes, and reads anew the next time", function()
      app:handle("quit")
      assert.equal(0, #app.pages)
      assert.is_true(last("boards").killed)
      app:handle("boards")
      pass()
      reply(last("boards"), { items = { board("kitchen") } })
      has(pass(), "kitchen")
      app:handle("quit")
      app:handle("boards")
      pass()
      assert.equal(3, #all("boards"))
    end)
  end)
end)
