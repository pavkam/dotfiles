-- The Notes list and editor with the real backend on scratch files. A test can
-- hold a command, or let it finish and lose its reply.
-- Run with: busted (from .config/rex)
package.path = "lib/?.lua;" .. package.path
local lfs = require("lfs")
local json = require("tests.support.json")
local ui = dofile("lib/ui.lua")
local root = lfs.currentdir()
local LOST = "ssh: connection lost"

describe("Notes", function()
  local saved, clock, dir, cwd, jobs, held, splits, renamed

  before_each(function()
    saved, clock = { rex = _G.rex, ui = _G.ui }, math.ceil(os.clock())
    dir = os.tmpname()
    os.remove(dir)
    for _, name in ipairs({ "", "/one", "/two", "/data" }) do assert(lfs.mkdir(dir .. name)) end
    cwd, jobs, held, splits, renamed = dir .. "/one", {}, {}, {}, {}
  end)
  after_each(function()
    _G.rex, _G.ui = saved.rex, saved.ui
    assert(dir:match("^/tmp/"))
    os.execute("rm -rf '" .. dir .. "'")
  end)

  local function slurp(path)
    local file = io.open(path, "rb")
    if not file then return nil end
    local text = file:read("*a")
    file:close()
    return text
  end
  -- Runs the backend for real, as the other side would.
  local function apply(job)
    if job.answer then return job.answer end
    local input = io.open(dir .. "/stdin", "wb")
    input:write(job.stdin or "")
    input:close()
    local words = {}
    for i, word in ipairs(job.argv) do words[i] = "'" .. word .. "'" end
    local command = "XDG_DATA_HOME='%s/data' PYTHONDONTWRITEBYTECODE=1 %s"
      .. " < %s/stdin > %s/out 2> %s/err; echo $? > %s/code"
    os.execute(command:format(dir, table.concat(words, " "), dir, dir, dir, dir))
    local code = tonumber(slurp(dir .. "/code"))
    job.answer = { ok = code == 0, code = code, stdout = slurp(dir .. "/out"), stderr = slurp(dir .. "/err") }
    return job.answer
  end
  local function request(target, op, input)
    return apply{ argv = { "python3", root .. "/backend", "notes", target, op }, stdin = input }
  end
  local function home() return dir .. "/data/rex/notes.json" end
  local function folder(name) return dir .. "/" .. name .. "/.rex/notes.json" end
  local function add(target, text) return (request(target, "add", text).stdout:gsub("%s+$", "")) end
  local function edit(target, id, original, text)
    assert(request(target, "edit", json.encode{ id = id, original = original, text = text }).ok)
  end
  local function texts(path)
    local found = {}
    for i, note in ipairs(json.decode(slurp(path) or "[]")) do found[i] = note.text end
    return found
  end

  local function launch(args, reload_state)
    local app
    local host = { args = args, session_id = "s", block_id = "viewer", json = json, exec = {},
      block = { call = function(_, method)
        if method == "process" then return { foreground = { name = "bash", pid = 1 }, child = { pid = 1 } } end
        if method == "list_dir" then return { status = "ok", path = cwd } end
      end },
      session = { list_blocks = function() return { blocks = {} } end,
        set_block_label = function(opts) renamed[#renamed + 1] = opts.label return {} end,
        new_split = function(spec) splits[#splits + 1] = spec return {} end },
      call = function() return {} end }
    function host.exec.start(argv, options)
      local job = { argv = argv, op = argv[#argv], target = argv[#argv - 1], stdin = options and options.stdin }
      function job:running() return not self.result and not self.killed end
      function job:kill() self.killed = true end
      function job:wait()
        if not self.result then self.result = apply(self) end
        return self.result
      end
      if argv[3] ~= "notes" then job.result = { ok = false, code = 1, stdout = "", stderr = "" }
      elseif not held[job.op] then job.result = apply(job) end
      jobs[#jobs + 1] = job
      return job
    end
    setmetatable(host.exec, { __call = function(_, argv, options)
      local job = host.exec.start(argv, options)
      return job:wait()
    end })
    local facade = setmetatable({ reload_state = reload_state }, { __index = ui })
    function facade.plugin_dir() return root .. "/plugins/notes/" end
    function facade.preferences() return ui.preferences("notes", false) end
    function facade.relaunch(options) return { "rex", "do", "notes", options } end
    function facade.app(opts)
      opts.host = host
      app = ui.app(opts)
      function app:run(status) self.status = status end
      return app
    end
    _G.rex, _G.ui = host, facade
    assert(loadfile("plugins/notes/viewer.lua"))()
    return app
  end

  -- Passes of the run loop, which also decides whether a closed page may go.
  local function pass(app, times, seconds)
    for _ = 1, times or 4 do
      clock = clock + (seconds or 0.1)
      app:poll_work(clock)
      if app.closed then app:holds_close() end
    end
    return (table.concat((app:frame(90, 24)), "\n"):gsub("\27%[[%d;]*m", ""))
  end
  local function reread(app) return pass(app, 4, 10) end
  local function gone(app) return app.closed and not app:holds_close() end
  local function has(text, words) assert(text:find(words, 1, true), "Missing " .. words .. " in\n" .. text) end
  local function lacks(text, words) assert(not text:find(words, 1, true), words .. " in\n" .. text) end
  local function type_text(app, text) app:handle("insert", text) end
  local function last(op)
    for i = #jobs, 1, -1 do if jobs[i].op == op then return jobs[i], i end end
  end
  local function count(op)
    local n = 0
    for _, job in ipairs(jobs) do if job.op == op then n = n + 1 end end
    return n
  end
  -- The command did its work, but the answer never came back.
  local function lose(job)
    apply(job)
    job.result = { ok = false, code = 255, stdout = "", stderr = LOST }
  end
  local function fail(job) job.result = { ok = false, code = 255, stdout = "", stderr = LOST } end
  local function answer(job) job.result = apply(job) end

  local function editor(id, target)
    local app = launch{ note_store = { target = target or home() }, note_id = id }
    pass(app)
    app:handle("last")
    return app
  end
  local function new_note(target)
    local app = launch{ note_store = target or { target = home() }, new_note = true }
    pass(app)
    return app
  end
  local function browser(args)
    args = args or {}
    args.work_block, args.directory = args.work_block or "work", args.directory or dir .. "/one"
    local app = launch(args)
    pass(app)
    return app
  end

  describe("editor", function()
    it("keeps one note when the reply to the first save is lost", function()
      local app = new_note()
      type_text(app, "New")
      held.edit = true
      app:handle("save")
      pass(app)
      lose(last("edit"))
      held.inspect = true -- no read tells it either
      has(pass(app), LOST)
      held.inspect = nil
      app:handle("save")
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      pass(app)
      answer(last("edit"))
      pass(app)
      assert.same({ "New" }, texts(home()))
      assert.equal(1, #renamed)
    end)

    it("keeps an unconfirmed save on screen until a read shows it", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit, held.inspect = true, true
      app:handle("save")
      pass(app)
      lose(last("edit"))
      has(pass(app), "Couldn't confirm the save · " .. LOST)
      app:handle("left")
      has(pass(app), "Couldn't confirm the save · " .. LOST)
      held.inspect = nil
      answer(last("inspect"))
      local text = pass(app)
      has(text, "Saved")
      lacks(text, "Couldn't confirm")
      lacks(text, "●")
      assert.equal(1, count("edit"))
    end)

    it("saves on from a text whose reply was lost", function()
      local id = add(home(), "O")
      local app = editor(id)
      type_text(app, "1")
      held.edit, held.inspect = true, true
      app:handle("save")
      pass(app)
      lose(last("edit"))
      pass(app)
      type_text(app, "2")
      app:handle("save")
      pass(app)
      answer(last("edit"))
      has(pass(app), "Saved")
      assert.same({ "O12" }, texts(home()))
      assert.is_true(app:can_reload())
    end)

    it("takes the text a read finds for saved, and only that one", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit = true
      app:handle("save")
      pass(app)
      lose(last("edit"))
      pass(app)
      local text = reread(app)
      lacks(text, LOST)
      lacks(text, "●")
      -- T1 is found while T2 is on its way.
      type_text(app, "2")
      app:handle("save")
      pass(app)
      lose(last("edit"))
      held.inspect = true
      pass(app)
      type_text(app, "3")
      app:handle("save")
      pass(app)
      held.inspect = nil
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      has(reread(app), "●")
      assert.same({ "O12" }, texts(home()))
      assert.is_false(app:can_reload())
      answer(last("edit"))
      lacks(reread(app), "●")
      assert.same({ "O123" }, texts(home()))
    end)

    it("reports an old text that arrives after a later save", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit = true
      app:handle("save")
      pass(app)
      local late = last("edit")
      fail(late) -- it goes on somewhere
      pass(app)
      app:handle("backspace")
      assert.equal("O", app.focus.value)
      app:handle("save") -- O again, so that O is what is stored
      pass(app)
      assert.are_not.equal(late, last("edit"))
      answer(last("edit"))
      has(pass(app), "Saved")
      type_text(app, " more")
      apply(late)
      assert.same({ "O1" }, texts(home()))
      has(reread(app), "Changed elsewhere")
      assert.equal("O more", app.focus.value)
    end)

    it("keeps what is typed during a save, and marks it unsaved", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit = true
      app:handle("save")
      type_text(app, "2")
      pass(app)
      answer(last("edit"))
      has(reread(app), "●")
      assert.equal("O12", app.focus.value)
      assert.same({ "O1" }, texts(home()))
      held.edit = nil
      app:handle("save")
      lacks(reread(app), "●")
      assert.same({ "O12" }, texts(home()))
    end)

    it("ignores a read that began before the save", function()
      local app = editor(add(home(), "O"))
      held.inspect = true
      pass(app, 2, 10)
      local old = last("inspect")
      apply(old) -- it has read O
      type_text(app, "1")
      app:handle("save")
      pass(app)
      old.result = old.answer
      local text = pass(app)
      lacks(text, "elsewhere")
      assert.equal("O1", app.focus.value)
      held.inspect = nil
      answer(last("inspect"))
      lacks(reread(app), "elsewhere")
      assert.equal("O1", app.focus.value)
    end)

    it("saves on Esc and closes only when that has ended", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit = true
      app:handle("quit")
      has(pass(app), "Saving")
      assert.is_false(gone(app))
      answer(last("edit"))
      pass(app)
      assert.is_true(gone(app))
      assert.same({ "O1" }, texts(home()))
      app:shutdown()
      assert.equal(1, count("edit"))
    end)

    it("stays with the draft when the save on Esc fails", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit = true
      app:handle("quit")
      pass(app)
      fail(last("edit"))
      has(pass(app), LOST)
      app:handle("left") -- the notice of the close goes
      has(reread(app), "The stored note is unchanged")
      assert.is_nil(app.closed)
      assert.equal("O1", app.focus.value)
      held.edit = nil
      app:handle("quit")
      pass(app)
      assert.is_true(gone(app))
      assert.same({ "O1" }, texts(home()))
    end)

    it("sends one save for F2 and then Esc, and finishes it when the pane goes away", function()
      local app = editor(add(home(), "O"))
      type_text(app, "1")
      held.edit = true
      app:handle("save")
      app:handle("quit")
      pass(app)
      app:shutdown()
      assert.equal(1, count("edit"))
      assert.same({ "O1" }, texts(home()))
    end)

    it("never writes over another change, and can discard its own", function()
      local id = add(home(), "O")
      local app = editor(id)
      type_text(app, " mine")
      edit(home(), id, "O", "theirs")
      app:handle("save")
      has(pass(app), "hanged elsewhere")
      assert.same({ "theirs" }, texts(home()))
      assert.equal("O mine", app.focus.value)
      app:handle("discard")
      app:handle("discard")
      pass(app)
      assert.equal("theirs", app.focus.value)
      assert.is_true(app:can_reload())
    end)

    it("refuses a reload while a save is on its way or its result is unknown", function()
      local app = editor(add(home(), "O"))
      assert.is_true(app:can_reload())
      type_text(app, "1")
      held.edit, held.inspect = true, true
      app:handle("save")
      assert.is_false(app:can_reload())
      pass(app)
      app:handle("discard")
      has(pass(app), "Still saving")
      fail(last("edit"))
      pass(app)
      app:handle("backspace")
      assert.is_false(app:can_reload())
    end)

    it("does not bring back a new note that was stored and deleted", function()
      local app = new_note()
      type_text(app, "New")
      held.edit = true
      app:handle("save")
      pass(app)
      local late = last("edit")
      fail(late)
      pass(app)
      app:handle("save")
      pass(app)
      answer(last("edit"))
      pass(app)
      local note = json.decode(slurp(home()))[1]
      request(home(), "delete", json.encode{ id = note.id, original = "New" })
      assert.is_false(apply(late).ok)
      assert.same({}, texts(home()))
      reread(app)
      assert.is_true(gone(app))
    end)

    it("saves a new note although another pane wrote in between", function()
      local app = new_note()
      type_text(app, "New")
      held.edit = true
      app:handle("save")
      pass(app)
      add(home(), "Other")
      local first = last("edit")
      answer(first)
      pass(app)
      assert.are_not.equal(first, last("edit"))
      answer(last("edit"))
      has(pass(app), "Saved")
      assert.same({ "New", "Other" }, texts(home()))
    end)

    it("asks before it stores a new note again that may have been deleted", function()
      local app = new_note()
      type_text(app, "New")
      held.edit = true
      app:handle("save")
      pass(app)
      local first = last("edit")
      fail(first) -- no reply, but it is still running
      pass(app)
      app:handle("save")
      pass(app)
      local second = last("edit")
      assert.are_not.equal(first, second)
      apply(first)
      local note = json.decode(slurp(home()))[1]
      request(home(), "delete", json.encode{ id = note.id, original = "New" })
      answer(second)
      local text = pass(app)
      assert.equal(2, count("edit"))
      assert.same({}, texts(home()))
      has(text, "may have been saved and deleted")
      assert.equal("New", app.focus.value)
      app:handle("save") -- now it is the user's decision
      pass(app)
      answer(last("edit"))
      has(pass(app), "Saved")
      assert.same({ "New" }, texts(home()))
    end)

    it("never repeats a save by itself when the answer is not a clear refusal", function()
      local app = new_note()
      type_text(app, "New")
      held.edit = true
      app:handle("save")
      pass(app)
      last("edit").result = { ok = false, code = 255, stdout = "", stderr = "Notes changed meanwhile. " .. LOST }
      has(pass(app), "The note isn't stored yet")
      assert.equal(1, count("edit"))
      app:handle("save")
      pass(app)
      last("edit").result = { ok = false, code = 4, stdout = "half", stderr = "Notes changed meanwhile" }
      pass(app)
      assert.equal(2, count("edit"))
    end)

    it("keeps only the last few texts without a reply", function()
      local app = editor(add(home(), "O"))
      held.edit, held.inspect = true, true
      for _ = 1, 12 do
        type_text(app, "x")
        app:handle("save")
        pass(app)
        fail(last("edit"))
        pass(app)
      end
      local input = json.decode(last("edit").stdin)
      assert.equal("O" .. ("x"):rep(12), input.text)
      assert.equal(8, #input.sent)
      assert.equal("O" .. ("x"):rep(11), input.sent[8])
      app:handle("save")
      pass(app)
      answer(last("edit"))
      has(pass(app), "Saved")
      assert.same({ "O" .. ("x"):rep(12) }, texts(home()))
    end)

    it("says so when it cannot make an ID", function()
      local app = new_note()
      type_text(app, "New")
      local open = io.open
      io.open = function(path, mode) -- luacheck: ignore
        if path == "/dev/urandom" then return { read = function() return "short" end, close = function() end } end
        return open(path, mode)
      end
      local ok, text = pcall(function() app:handle("save") return pass(app) end)
      io.open = open -- luacheck: ignore
      assert(ok, text)
      has(text, "Cannot make an ID")
      assert.equal(0, count("edit"))
    end)

    it("leaves nothing behind when an empty draft is closed", function()
      local app = new_note{ target = "folder:" .. dir .. "/two", directory = dir .. "/two" }
      app:handle("quit")
      pass(app)
      assert.is_true(gone(app))
      assert.is_nil(lfs.attributes(dir .. "/two/.rex"))
    end)
  end)

  describe("list", function()
    it("deletes only the text it showed", function()
      local id = add(home(), "O")
      local app = browser()
      app:handle("delete")
      has(pass(app), "Delete “O”?")
      edit(home(), id, "O", "Changed")
      app:handle("accelerator", "d")
      has(pass(app), "changed elsewhere")
      assert.same({ "Changed" }, texts(home()))
      has(reread(app), "Changed")
      app:handle("delete")
      pass(app)
      app:handle("accelerator", "d")
      has(pass(app), "Deleted")
      assert.same({}, texts(home()))
    end)

    it("deletes and renames in the store that the question showed", function()
      add("folder:" .. dir .. "/one", "Same")
      add("folder:" .. dir .. "/two", "Same")
      local app = browser()
      app:handle("rename")
      pass(app)
      app:handle("select_all")
      app:handle("text", "Renamed")
      cwd = dir .. "/two"
      reread(app)
      app:handle("open")
      pass(app)
      assert.same({ "Renamed" }, texts(folder("one")))
      assert.same({ "Same" }, texts(folder("two")))
      cwd = dir .. "/one"
      reread(app)
      app:handle("delete")
      cwd = dir .. "/two"
      reread(app)
      app:handle("accelerator", "d")
      pass(app)
      assert.same({}, texts(folder("one")))
      assert.same({ "Same" }, texts(folder("two")))
    end)

    it("says that it loads until every group has answered or failed", function()
      add(home(), "At home")
      held.inspect = true
      local app = browser()
      local text = pass(app)
      assert.equal(2, select(2, text:gsub("Loading…", ""))) -- under Folder and under Home
      lacks(text, "No notes")
      local folder_read, home_read
      for _, job in ipairs(jobs) do
        if job.op == "inspect" then
          if job.target:find("^folder:") then folder_read = job else home_read = job end
        end
      end
      answer(home_read)
      text = pass(app)
      has(text, "At home")
      has(text, "Folder")
      has(text, "Loading…")
      answer(folder_read)
      text = pass(app)
      has(text, "At home")
      lacks(text, "Loading…")
    end)

    it("does not call notes missing that it could not read", function()
      held.inspect = true
      local app = browser()
      for _ = 1, 8 do
        for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then fail(job) end end
        pass(app, 4, 1)
      end
      local text = pass(app)
      has(text, "Notes unavailable")
      lacks(text, "Retry") -- Ctrl+R makes a note here
      has(text, LOST)
      lacks(text, "No notes yet")
      held.inspect = nil
      app:handle("refresh")
      text = pass(app)
      has(text, "No notes yet")
      lacks(text, LOST)
    end)

    local function lost_delete(app)
      held.delete, held.inspect = true, true
      app:handle("delete")
      pass(app)
      app:handle("accelerator", "d")
      pass(app)
      return last("delete")
    end
    local function fail_reads(app)
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then fail(job) end end
      return pass(app)
    end

    it("keeps an unconfirmed delete on screen until a read shows that it worked", function()
      add(home(), "O")
      local app = browser()
      pass(app, 1, 10)
      lose(lost_delete(app))
      pass(app)
      has(fail_reads(app), "Couldn't confirm the delete of “O” · " .. LOST)
      app:handle("down")
      has(pass(app), "Couldn't confirm the delete of “O”") -- a key does not make it known
      held.inspect = nil
      app:handle("refresh")
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      local text = reread(app)
      has(text, "Deleted “O”")
      lacks(text, "Couldn't confirm")
      lacks(text, LOST)
      assert.equal(1, count("delete"))
    end)

    it("says that a list with one store loads", function()
      held.inspect = true
      local app = launch{ path = home() }
      local text = pass(app)
      has(text, "Loading…")
      lacks(text, "No notes yet")
      fail(last("inspect"))
      text = pass(app, 4, 1)
      for _ = 1, 8 do text = fail_reads(app) pass(app, 2, 1) end
      has(text, "Notes unavailable")
      held.inspect = nil
      app:handle("refresh")
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      has(pass(app), "No notes yet")
    end)

    it("keeps the doubt about each delete until that one is settled", function()
      add(home(), "At home")
      add("folder:" .. dir .. "/one", "In folder")
      local app = browser()
      local function delete(name, finish)
        app:handle(name == "In folder" and "first" or "last")
        assert.equal(name, app.focus:current().text)
        held.delete, held.inspect = true, true
        app:handle("delete")
        pass(app)
        app:handle("accelerator", "d")
        pass(app)
        finish(last("delete"))
        pass(app)
      end
      delete("In folder", lose)
      has(fail_reads(app), "Couldn't confirm the delete of “In folder”")
      delete("At home", lose)
      has(fail_reads(app), "Couldn't confirm 2 deletes: “In folder”, “At home”")
      -- A clear answer about one says nothing about the other.
      delete("At home", answer)
      pass(app, 1, 5) -- its notice goes with a key
      app:handle("up")
      has(pass(app), "Couldn't confirm the delete of “In folder”")
      held.inspect = nil
      app:handle("refresh")
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      local text = reread(app)
      has(text, "Deleted “In folder”")
      lacks(text, "Couldn't confirm")
      assert.equal(3, count("delete"))
    end)

    it("deletes with the mouse, and the doubt outlives a click", function()
      add(home(), "O")
      add(home(), "Other")
      local app = browser()
      local function click(words)
        local rows = pass(app)
        local y = 0
        for line in (rows .. "\n"):gmatch("(.-)\n") do
          y = y + 1
          local at = line:find(words, 1, true)
          if at then
            local x = ui.width(line:sub(1, at - 1)) + 2
            app:handle("click", y, x)
            app:handle("release", y, x)
            return
          end
        end
        error("No " .. words .. " in\n" .. rows)
      end
      local name = app.focus:current().text
      held.delete, held.inspect = true, true
      click("F8 Delete")
      click("[ Delete ]")
      pass(app)
      fail(last("delete"))
      pass(app)
      has(fail_reads(app), "Couldn't confirm the delete of “" .. name .. "”")
      click(name == "O" and "Other" or "O  ")
      has(pass(app), "Couldn't confirm the delete of “" .. name .. "”")
      assert.equal(1, count("delete"))
    end)

    it("says that a note is still here when the delete did not arrive", function()
      add(home(), "O")
      local app = browser()
      lost_delete(app).result = { ok = false, code = 137, stdout = "", stderr = "Killed" }
      held.inspect = nil
      pass(app)
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      has(pass(app), "“O” is still here · F8 tries again")
      assert.equal(1, count("delete"))
      held.delete = nil
      app:handle("delete")
      lacks(pass(app), "still here")
      app:handle("accelerator", "d")
      has(pass(app), "Deleted “O”")
      assert.same({}, texts(home()))
    end)

    it("notices a delete that arrives late", function()
      add(home(), "O")
      local app = browser()
      local late = lost_delete(app)
      fail(late)
      held.inspect = nil
      pass(app)
      for _, job in ipairs(jobs) do if job.op == "inspect" and job:running() then answer(job) end end
      has(pass(app), "is still here")
      apply(late)
      local text = reread(app)
      has(text, "Deleted “O”")
      lacks(text, "still here")
    end)

    it("takes a command that never started for a plain failure", function()
      add(home(), "O")
      local app = browser()
      lost_delete(app).result = { ok = false, code = 1, stdout = "", stderr = "Disk full" }
      held.inspect = nil
      local text = pass(app)
      has(text, "Disk full")
      lacks(text, "Couldn't confirm")
      app:handle("down")
      lacks(pass(app), "Disk full")
    end)

    it("can repeat a rename and a delete whose reply was lost", function()
      add(home(), "O\nbody")
      local app = browser()
      held.edit, held.inspect = true, true
      app:handle("rename")
      pass(app)
      app:handle("select_all")
      app:handle("text", "One")
      app:handle("open")
      pass(app)
      lose(last("edit"))
      pass(app)
      has(fail_reads(app), "Couldn't confirm the rename")
      held.inspect = nil
      app:handle("select_all")
      app:handle("text", "Two")
      app:handle("open")
      pass(app)
      answer(last("edit"))
      reread(app)
      assert.same({ "Two\nbody" }, texts(home()))
      held.delete = true
      app:handle("delete")
      pass(app)
      app:handle("accelerator", "d")
      pass(app)
      lose(last("delete"))
      has(pass(app), "Deleted “Two”")
      has(reread(app), "No notes yet")
      assert.equal(1, count("delete"))
    end)

    it("keeps the notes of a group whose read fails, and the other group goes on", function()
      add(home(), "At home")
      add("folder:" .. dir .. "/one", "In folder")
      local app = browser()
      has(pass(app), "In folder")
      local file = io.open(home(), "w")
      file:write("[{]")
      file:close()
      add("folder:" .. dir .. "/one", "Newer")
      local text = reread(app)
      has(text, "At home")
      has(text, "Newer")
      has(text, "Cannot read Notes JSON")
      file = io.open(home(), "w")
      file:write('[{"id":"a","text":"Back"}]')
      file:close()
      app:handle("refresh")
      text = pass(app)
      has(text, "Back")
      lacks(text, "At home")
    end)

    it("keeps the first note selected until a key, then the chosen one", function()
      add(home(), "At home")
      add("folder:" .. dir .. "/one", "First")
      add("folder:" .. dir .. "/two", "Second")
      local app = browser()
      assert.equal("First", app.focus:current().text)
      app:handle("down")
      assert.equal("At home", app.focus:current().text)
      cwd = dir .. "/two"
      has(reread(app), "Second")
      assert.equal("At home", app.focus:current().text)
      app:handle("up")
      assert.equal("Second", app.focus:current().text)
    end)

    it("waits for the work pane's host, and leaves the shared answer alone", function()
      local app = launch{ work_block = "work", directory = dir .. "/one" }
      app:frame(90, 24)
      app:handle("new_folder")
      local text = pass(app, 1)
      assert.equal(0, #splits)
      has(text, "Still looking for the work folder")
      cwd = nil
      local other = launch{ work_block = "work", directory = dir .. "/one" }
      pass(other)
      other:handle("new_folder")
      assert.equal("folder:" .. dir .. "/one", splits[1].layout.block.options.command[4].note_store.target)
      assert.is_nil(ui.queries(other.host):get{ "ui.host", "work", false, false }.cwd)
      assert.is_nil(other.where.cwd)
    end)
  end)
end)
