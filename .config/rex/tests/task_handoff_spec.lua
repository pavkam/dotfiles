-- What the Tasks board does with other panes: it hands over to a new board,
-- watches the panes it opened and picks a folder. None of it may block a frame.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")
local tasks = require("tests.support.tasks")
local json = require("tests.support.json")

describe("The Tasks board and other panes", function()
  local app, host, clock, jobs, launches, panes, focused, splits, closed, saved
  before_each(function()
    clock, jobs, launches, closed, saved = os.clock(), {}, {}, {}, _G.rex
    panes, splits, focused = { "viewer" }, 0, nil
    local project = { id = 1, kind = "project", title = "Garden", total = 0, completed = 0, effective_status = "open",
      agent = "a", block_id = "block:a", description = "" }
    host = { session_id = "s", block_id = "viewer", json = json, exec = {},
      -- These wait for Rex, so nothing on the way of a frame or a key may call them.
      block = { call = function(_, method) if method ~= "process" then error("Blocking " .. method) end end },
      session = { list_blocks = function() error("Blocking list_blocks") end,
        set_block_label = function() return {} end,
        focus_block = function(spec) focused = spec.block_id return true end,
        new_split = function()
          splits = splits + 1
          panes[#panes + 1] = "child" .. splits
          return { block_ids = { "child" .. splits } }
        end },
      call = function(method, args)
        if method == "block.close" then closed[#closed + 1] = args.block_id end
        return {}
      end }
    function host.exec.start(argv, options)
      local line = table.concat(argv, " ")
      local job = { argv = argv, line = line }
      function job:running() return not self.result end
      function job:kill() self.result, self.killed = { ok = false, code = -1, stdout = "", stderr = "" }, true end
      function job:wait() return self.result end
      if line:find("open_tasks", 1, true) then job.kind, launches[#launches + 1] = "launch", job
      elseif line:find("program_status", 1, true) then job.kind = "status"
      elseif line:find("list_dir", 1, true) then job.kind = "folder"
      elseif line:find("session.list_blocks", 1, true) then job.kind = "panes"
      else
        local request = json.decode(options.stdin or "{}")
        if not request.since then
          job.result = { ok = true, code = 0, stderr = "",
            stdout = json.encode{ revision = 1, items = request.op == "screen" and { project } or {} } }
        end
      end
      jobs[#jobs + 1] = job
      return job
    end
    _G.rex = host -- a command for a child viewer names the running one
  end)
  after_each(function() _G.rex = saved end)

  local function pass(count, seconds)
    for _ = 1, count or 4 do
      clock = clock + (seconds or 0.1)
      app:poll_work(clock)
    end
    return (table.concat((app:frame(100, 24)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function open(kind)
    for i = #jobs, 1, -1 do if jobs[i].kind == kind and jobs[i]:running() then return jobs[i] end end
  end
  local function reply(job, value) job.result = { ok = true, code = 0, stdout = json.encode(value), stderr = "" } end
  local function fail(job, text, extra)
    job.result = { ok = false, code = 1, stdout = "", stderr = text or "" }
    for name, value in pairs(extra or {}) do job.result[name] = value end
  end
  local function works()
    for _, item in ipairs(app:work(clock)) do if item.kind == "busy" then return true end end
    return false
  end
  -- Opens the board of a folder in this pane, with Boards and its folder dialog.
  local function choose(path)
    app:handle("boards")
    pass()
    app:handle(app:binding("\15"))
    pass()
    pass()
    local folder = open("folder")
    assert.truthy(folder, "The chooser reads its folder in the background")
    reply(folder, { status = "ok", path = path, entries = {} })
    pass()
    pass()
    reply(open("folder"), { status = "ok", path = "/", entries = { { name = path:sub(2) } } })
    pass()
    app:handle("open")
    pass()
  end

  describe("handing over", function()
    local follow
    before_each(function()
      follow = ui.host.follow
      app = nil
    end)
    -- The board of a remote folder, with F5 pressed.
    local function remote()
      app = tasks.launch(ui, host, { store = "store", source_block = "source", board = "local",
        repository = { host = "rigbox", path = "/tmp", id = "ssh:rigbox" } })
      pass()
      app:handle("local_board")
    end
    after_each(function() ui.host.follow = follow end)
    -- A board of this machine whose pane went to another one. It can open other
    -- boards too, unlike the board of a remote folder.
    local function moved()
      function ui.host.follow() return { kind = "ssh", id = "ssh:box", label = "box" } end
      app = tasks.launch(ui, host, { store = "store", source_block = "source", board = "local" })
      pass()
      app:handle("local_board")
      pass()
      assert.falsy(launches[1].line:find("local_board=true", 1, true))
    end

    it("opens one board, and the page goes on", function()
      remote()
      has(pass(), "Opening board…")
      app:handle("local_board")
      has(pass(), "Opening board…") -- a key doesn't end the notice
      assert.equal(1, #launches)
      has(launches[1].line, "handoff=true local_board=true")
      assert.is_true(works())
      assert.is_false(app:can_reload())
      reply(launches[1], { block_ids = { "other" } })
      pass()
      reply(open("status"), { records = {} })
      pass(8)
      assert.falsy(app.closed or focused)
      reply(open("status"), { records = { { app = "rex-tasks", id = "board-loaded" } } })
      pass()
      assert.equal("other", focused)
      assert.is_true(app.closed)
      assert.is_false(works())
      assert.equal(1, #launches)
    end)

    local function launched()
      pass()
      reply(launches[1], { block_id = "other" })
      return pass()
    end
    local ready = { records = { { app = "rex-tasks", id = "board-loaded" } } }

    it("doesn't bring back someone who went to another tab", function()
      remote()
      launched()
      local call = host.call
      function host.call(method, args)
        if method ~= "session.view" then return call(method, args) end
        return { active_window_id = "elsewhere",
          windows = { { window_id = "here", layers = { { blocks = { { block_id = "viewer" } } } } } } }
      end
      reply(open("status"), ready)
      pass()
      assert.is_true(app.closed)
      assert.is_nil(focused)
    end)

    it("asks again after a failed look, and starts nothing to wait", function()
      remote()
      launched()
      for i = 1, 3 do -- each failure doubles the rest
        fail(open("status"), i == 1 and 'exec: "rex": executable file not found in $PATH' or "Rex is busy")
        pass(2, 2 ^ i + 1)
      end
      assert.falsy(app.closed)
      assert.is_true(works())
      reply(open("status"), ready)
      pass()
      assert.is_true(app.closed)
      for _, job in ipairs(jobs) do assert.not_equal("sleep", job.argv[1]) end
      assert.equal(1, #launches)
    end)

    it("keeps this board when the new one was closed", function()
      remote()
      launched()
      fail(open("status"), 'Error: block target "other" not found: session scope')
      has(pass(), "The new board was closed · Current board kept open")
      assert.falsy(app.closed or focused)
      assert.is_true(app:can_reload())
    end)

    it("takes a last look at the deadline before it gives up", function()
      remote()
      launched()
      reply(open("status"), { records = {} })
      pass()
      app:on_tick(os.time() + 46)
      assert.is_true(works())
      pass(1)
      reply(open("status"), { records = {} })
      pass(1)
      app:on_tick(os.time() + 47)
      has(pass(), "Board unavailable · Current board kept open")
      assert.falsy(app.closed or focused or works())
      pass(5, 10)
      assert.is_nil(open("status"))
      assert.equal(1, #launches)
    end)

    it("hands over when that last look finds the board", function()
      remote()
      launched()
      fail(open("status"), "Rex is busy")
      pass(1)
      app:on_tick(os.time() + 46)
      pass(1)
      reply(open("status"), ready)
      pass(1)
      assert.is_true(app.closed)
      assert.equal("other", focused)
    end)

    it("says why it can't tell at the deadline", function()
      remote()
      launched()
      app:on_tick(os.time() + 46)
      pass(1)
      fail(open("status"), "Rex is busy")
      pass(1)
      app:on_tick(os.time() + 47)
      has(pass(), "Cannot check the new board: Rex is busy")
      assert.falsy(app.closed)
    end)

    it("doesn't launch again by itself after an error", function()
      remote()
      pass()
      fail(launches[1], "No such action")
      has(pass(), "No such action · Current board kept open")
      pass(5, 10)
      assert.equal(1, #launches)
      app:handle("local_board")
      pass()
      assert.equal(2, #launches)
      fail(launches[2], "", { timed_out = true, code = -1 })
      has(pass(), "No answer in time, the new board may still open")
      assert.falsy(app.closed)
    end)

    it("waits under a dialog, and hands over once that is gone", function()
      moved()
      launched()
      local look = open("status")
      app:handle("boards")
      assert.equal(1, #app.pages)
      reply(look, ready)
      pass()
      assert.falsy(app.closed or focused)
      app:pop()
      app:on_tick(os.time() + 100)
      assert.is_true(app.closed)
      assert.equal("other", focused)
    end)

    it("closes when dismissed, and a late reply takes no focus", function()
      remote()
      pass()
      app.closed = true
      assert.is_true(app:holds_close()) -- the launch has not ended
      has(pass(), "Opening board… Closes when done")
      reply(launches[1], { block_id = "other" })
      pass()
      assert.is_false(app:holds_close())
      assert.is_true(app.closed)
      assert.is_nil(open("status"))
      assert.is_nil(focused)
    end)

    it("stays open when a launch fails while it closes", function()
      remote()
      pass()
      app.closed = true
      assert.is_true(app:holds_close())
      fail(launches[1], "No such action")
      has(pass(), "No such action")
      assert.is_true(app:holds_close())
      assert.falsy(app.closed)
    end)

    it("stops waiting for the new board when it is closed", function()
      remote()
      launched()
      local look = open("status")
      app.closed = true
      assert.is_false(app:holds_close())
      reply(look, ready)
      pass()
      assert.is_nil(focused)
    end)

    for _, stage in ipairs({ "launch", "status" }) do
      it("drops the handoff when another board opens here during " .. stage, function()
        moved()
        if stage == "status" then launched() end
        local late = stage == "launch" and launches[1] or open("status")
        choose("/work")
        assert.is_false(works())
        if late:running() then reply(late, stage == "launch" and { block_id = "other" } or ready) end
        pass(4, 1)
        assert.falsy(app.closed or focused or app.handoff)
        assert.is_nil(open("status"))
        assert.equal(1, #launches)
      end)
    end
  end)

  describe("the panes it opened", function()
    before_each(function()
      app = tasks.launch(ui, host, { store = "store", source_block = "source", board = "local" })
      pass()
    end)
    local function list()
      local blocks = {}
      for i, id in ipairs(panes) do blocks[i] = { block_id = id } end
      return { blocks = blocks }
    end
    local function answer()
      for _, job in ipairs(jobs) do if job.kind == "panes" and job:running() then reply(job, list()) end end
      return pass()
    end

    it("turns the key back when the pane was closed elsewhere", function()
      local function on()
        for _, hint in ipairs(app.hints) do if hint[1] == "F9" then return hint.checked end end
      end
      app:handle("decisions")
      pass()
      assert.is_true(on())
      answer()
      panes = { "viewer" }
      pass(2, 11)
      answer()
      assert.is_false(on())
    end)

    it("closes them for another board, and opens nothing instead", function()
      app:handle("decisions")
      answer()
      choose("/work")
      answer()
      assert.same({ "child1" }, closed)
      assert.equal(1, splits)
    end)
  end)
end)
