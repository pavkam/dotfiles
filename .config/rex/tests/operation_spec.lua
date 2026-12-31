-- An operation ends safely, also when its dialog or the viewer closes meanwhile.
-- Run with: busted (from .config/rex)
local ui = dofile("lib/ui.lua")

describe("an operation", function()
  local app, jobs, ran, clock, words, motion, report, result
  before_each(function()
    jobs, ran, words, clock, result = {}, {}, nil, math.ceil(os.clock()), nil
    motion, report = ui.motion_enabled(), ui.sys.report
    ui.set_motion(false)
    ui.sys.report = function(lines) words = table.concat(lines, " · ") end
    local host = { exec = { start = function(argv)
      local job = { argv = argv }
      function job:running() return not self.done end
      function job:wait()
        self.done = true
        ran[#ran + 1] = argv[1]
        return { ok = true, code = 0, stdout = "", stderr = "" }
      end
      -- Only a look is ever stopped, never a step of an operation.
      function job:kill() self.done = argv[1] == "look" or error("Killed " .. argv[1]) end
      jobs[#jobs + 1] = job
      return job
    end } }
    app = ui.app{ host = host, body = ui.label{ text = "Rows" } }
  end)
  after_each(function()
    ui.set_motion(motion)
    ui.sys.report = report
  end)

  -- A staged copy: publish is the step that counts, discard always runs.
  local function copy(work)
    local done
    for _, step in ipairs({ "copy", "publish" }) do
      if work.cancelled then break end
      work.exec({ step })
      done = step
    end
    work.exec({ "discard" })
    if result == "error" then error("broken", 0) end
    return done == "publish" and "Copied" or "Cancelled", result and { result }
  end
  local function draw(w, h) return (table.concat(app:frame(w or 70, h or 16), "\n"):gsub("\27%[[%d;]*m", "")) end
  local function start(run)
    app:prompt{ title = "Copy", label = "To", value = "/x", run = run or copy }
    draw()
    app:handle("open")
    return app.pages[#app.pages]
  end
  local function pass(seconds)
    clock = clock + (seconds or 0.1)
    app:poll_work(clock)
  end
  -- The step that runs ends.
  local function step()
    jobs[#jobs].done = true
    pass()
  end

  it("cleans up in its dialog when the page is popped, and closes then", function()
    local dialog = start()
    assert.is_nil(app:pop())
    assert.is_nil(app:pop())
    assert.equal(dialog, app.pages[1])
    assert.truthy(draw():find("Stopping", 1, true))
    step()
    assert.equal("discard", jobs[#jobs].argv[1])
    assert.is_nil(app:pop())
    step()
    assert.same({ "copy", "discard" }, ran)
    pass(5)
    assert.equal(0, #app.pages)
  end)

  it("keeps a result that needs attention on screen after a pop", function()
    result = "Check /x/.rex-files.a"
    local dialog = start()
    app:pop()
    step()
    step()
    pass(5)
    assert.equal(dialog, app.pages[1])
    assert.truthy(draw():find("Check /x/.rex-files.a", 1, true))
    assert.equal(dialog, app:pop())
    assert.equal(0, #app.pages)
  end)

  it("reports the step that was already sent, not the cancellation", function()
    start()
    step()
    assert.equal("publish", jobs[#jobs].argv[1])
    app:pop()
    step()
    step()
    assert.same({ "copy", "publish", "discard" }, ran)
    assert.truthy(draw():find("Copied", 1, true))
  end)

  it("never closes a newer dialog", function()
    local dialog = start()
    local newer = app:push(ui.app{ body = ui.label{ text = "Newer" } })
    step()
    step()
    step()
    pass(5)
    assert.same({ dialog, newer }, app.pages)
    assert.equal(newer, app:pop())
    pass(5)
    assert.equal(0, #app.pages)
  end)

  it("keeps the page below it as well", function()
    local page = app:push(ui.app{ host = app.host, body = ui.label{ text = "Page" } })
    page:prompt{ title = "Copy", label = "To", value = "/x", run = copy }
    draw()
    app:handle("open")
    assert.is_nil(app:pop())
    assert.equal(page, app.pages[1])
    step()
    step()
    assert.same({ "copy", "discard" }, ran)
    assert.equal(page, app:pop())
  end)

  it("holds a closing viewer until it has cleaned up", function()
    start()
    app.closed = true
    assert.is_true(app:holds_close())
    step()
    assert.is_true(app:holds_close())
    step()
    assert.is_false(app:holds_close())
    assert.is_true(app.closed)
    assert.same({ "copy", "discard" }, ran)
  end)

  it("keeps a closing viewer open when the result needs attention", function()
    for _, problem in ipairs({ "Check /x", "error" }) do
      jobs, ran, result = {}, {}, problem
      start()
      app.closed = true
      assert.is_true(app:holds_close())
      step()
      step()
      assert.is_true(app:holds_close())
      assert.is_nil(app.closed)
      assert.truthy(draw():find(problem == "error" and "broken" or problem, 1, true))
      app:handle("quit")
      assert.equal(0, #app.pages)
      app.closed = true
      assert.is_false(app:holds_close())
      app.closed = nil
    end
  end)

  it("ends with its cleanup when the viewer shuts down", function()
    for _, steps in ipairs({ 0, 1, 2 }) do
      jobs, ran = {}, {}
      start()
      for _ = 1, steps do step() end
      app:shutdown(app)
      assert.same(steps == 0 and { "copy", "discard" } or { "copy", "publish", "discard" }, ran)
      assert.is_nil(words)
      app.pages = {}
    end
  end)

  it("says after a shutdown what nobody can see any more", function()
    result = "Check /x/.rex-files.a"
    start()
    app:shutdown(app)
    assert.equal("Cancelled · Check /x/.rex-files.a", words)
    app.pages, result = {}, "error"
    start()
    app:shutdown(app)
    assert.equal("Operation failed · broken", words)
    app.pages, words = {}, nil
    start(function(work)
      work.exec({ "copy" })
      return nil, "Cannot clean up /x/.rex-files.a"
    end)
    app:shutdown(app)
    assert.equal("Nothing was done · Cannot clean up /x/.rex-files.a", words)
    app.pages, words = {}, nil
    start(function(work)
      work.exec({ "copy" })
      return nil
    end)
    app:shutdown(app)
    assert.is_nil(words)
  end)

  describe("that failed", function()
    local path = "/home/user/projects/example/archive/.rex-files.abcdefghij"
    local errors, runs, copied, answer
    local copy_text = ui.copy_text
    before_each(function()
      runs, copied, answer = 0, {}, true
      errors = { "/a/tree · Not confirmed: Connection lost. Check /b/tree and " .. path, "Refresh · /b" }
      ui.copy_text = function(text)
        copied[#copied + 1] = text
        return answer, not answer and "No clipboard" or nil
      end
    end)
    after_each(function() ui.copy_text = copy_text end)
    local function run(work)
      runs = runs + 1
      work:step("Moving tree", 0, 1)
      work.exec({ "move" })
      return "Move · 0 of 1 completed", errors
    end
    local dialogs = {
      prompt = function() start(run) end,
      confirm = function()
        app:confirm({ "Move 2 items?", "/x/one", "/x/two" }, nil, { verb = "Move", run = run })
        draw()
        app:handle("accelerator", "m")
      end,
      transfer = function()
        ui.transfer_dialog(app, { title = "Move files", verb = "&Move", source = "/a", value = "/b", icons = false,
          items = { { name = "one" } }, run = run })
        draw(100, 24)
        app:handle("open")
      end,
    }
    -- The text without the borders, breaks and scrollbar of the screen.
    local function plain(text) return (text:gsub("[│█%s]", "")) end

    for name, open in pairs(dialogs) do
      it("shows the whole reason where there is room, in a " .. name, function()
        open()
        step()
        for _, size in ipairs({ { 100, 24 }, { 64, 20 } }) do
          local text = draw(size[1], size[2])
          assert.truthy(plain(text):find(path, 1, true), text)
          assert.truthy(text:find("Refresh · /b", 1, true), text)
          assert.falsy(text:find("█ │", 1, true), text)
        end
        assert.truthy(draw(100, 24):find("Ctrl+C Copy", 1, true))
      end)

      it("copies it with the key as the terminal sends it, in a " .. name, function()
        open()
        assert.is_nil(app:binding("\3"))
        step()
        for i, raw in ipairs({ "\3", "[99;5u", "[99;9u" }) do
          app:handle("tab")
          app:handle(assert(app:binding(raw)))
          pass()
          assert.equal(i, #copied)
          assert.equal("Move · 0 of 1 completed\n" .. table.concat(errors, "\n"), copied[i])
          assert.truthy(draw(100, 24):find("Copied", 1, true))
        end
      end)

      it("scrolls it in a small pane, and can only be closed, in a " .. name, function()
        for i = 3, 12 do errors[i] = "Refresh · /b" .. i end
        errors[13] = "Last"
        for _, size in ipairs({ { 40, 12 }, { 30, 8 } }) do
          open()
          step()
          local text = draw(size[1], size[2])
          assert.truthy(text:find("█", 1, true), text)
          assert.falsy(text:find("Last", 1, true), text)
          for _ = 1, 12 do
            app:handle("page_down")
            draw(size[1], size[2])
          end
          text = draw(size[1], size[2])
          assert.truthy(text:find("Last", 1, true), text)
          app:handle("wheel_up")
          assert.not_equal(text, draw(size[1], size[2]))
          for _ = 1, 12 do app:handle("page_up") end
          assert.truthy(draw(size[1], size[2]):find("/a/tree", 1, true))
          local before = runs
          app:handle("accelerator", "m")
          app:handle("accelerator", "o")
          assert.equal(before, runs)
          assert.equal(1, #app.pages)
          app:handle("open") -- Close has the focus
          assert.equal(0, #app.pages)
        end
      end)
    end

    it("names the key also below a long summary", function()
      start(function(work)
        work.exec({ "move" })
        return "Move · 0 of 1 completed · 1 not confirmed", errors
      end)
      step()
      for _, size in ipairs({ { 100, 24 }, { 56, 20 }, { 46, 20 }, { 40, 12 } }) do
        local text = draw(size[1], size[2])
        assert.truthy(text:find("Ctrl+C Copy", 1, true), text)
      end
      local text = draw(56, 20)
      assert.truthy(text:find("1 not confirmed", 1, true), text)
      assert.truthy(plain(text):find(path, 1, true), text)
    end)

    it("copies the reason as it is, only on Ctrl+C, and says so", function()
      errors[1] = errors[1] .. "\27[31m  x"
      start(run)
      app:handle("copy")
      assert.same({}, copied)
      step()
      assert.falsy(app:frame(100, 24)[1]:find("\27[31m  x", 1, true))
      assert.same({}, copied)
      app:handle("copy")
      pass()
      assert.same({ "Move · 0 of 1 completed\n" .. errors[1] .. "\n" .. errors[2] }, copied)
      assert.truthy(draw(100, 24):find("Copied", 1, true))
      answer = false
      app:handle("copy")
      pass()
      assert.truthy(draw(100, 24):find("No clipboard", 1, true))
      assert.equal(1, #app.pages)
      assert.equal(1, runs)
    end)
  end)

  it("stays open to say why nothing was done", function()
    start(function(work)
      work.exec({ "copy" })
      return nil, "Cannot clean up /x"
    end)
    app.closed = true
    assert.is_true(app:holds_close())
    step()
    assert.is_true(app:holds_close())
    assert.is_nil(app.closed)
    assert.truthy(draw():find("Cannot clean up /x", 1, true))
  end)

  it("stops the reads of a page at once when it shuts down", function()
    local killed
    app.host.exec.start = function()
      return { running = function() return true end, wait = function() error("waited", 0) end,
        kill = function() killed = true end }
    end
    app:effect("read", function(exec) exec({ "ls" }) end)
    app:shutdown(app)
    assert.is_true(killed)
  end)

  describe("after a question", function()
    local function ask(run, opts)
      opts = opts or {}
      opts.verb, opts.run = "Delete", run
      app:confirm({ "Delete 2 items?", "/x/one", "/x/two" }, nil, opts)
      draw()
      app:handle("right")
      app:handle("tab")
      app:handle("open")
      return app.pages[1]
    end

    it("works in the dialog, at every size", function()
      ask(function(work)
        work:step("Deleting one", 0, 2)
        return copy(work)
      end)
      assert.equal(1, #jobs)
      for _, size in ipairs({ { 100, 24 }, { 46, 12 }, { 30, 6 } }) do
        local text = draw(size[1], size[2])
        assert.truthy(text:find("Deleting one", 1, true), text)
        assert.truthy(text:find("■ Cancel", 1, true), text)
      end
      app:handle("open") -- Cancel has the focus
      step()
      step()
      assert.same({ "copy", "discard" }, ran)
      pass(5)
      assert.equal(0, #app.pages)
    end)

    it("starts once and shows what failed", function()
      result = "/x/two · Permission denied"
      ask(copy)
      app:handle("accelerator", "d")
      assert.equal(1, #jobs)
      step()
      step()
      step()
      assert.truthy(draw():find("Permission denied", 1, true))
      app:handle("quit")
      assert.equal(0, #app.pages)
    end)

    it("shows the reason when the question no longer holds, and leaves a newer dialog alone", function()
      local dialog = ask(function(work)
        work.exec({ "look" })
        return nil, "Source directory changed"
      end)
      local newer = app:push(ui.app{ body = ui.label{ text = "Newer" } })
      step()
      assert.same({ dialog, newer }, app.pages)
      app:pop()
      assert.truthy(draw():find("Source directory changed", 1, true))
      app:handle("accelerator", "d")
      assert.equal(1, #jobs)
      app:handle("quit")
      assert.equal(0, #app.pages)
    end)

    it("shows the reason in a small pane too", function()
      ask(function() return nil, "Folder changed" end)
      assert.truthy(draw(30, 6):find("Folder changed", 1, true))
      app:handle("quit")
      result = "Permission denied"
      start()
      step()
      step()
      step()
      assert.truthy(draw(30, 6):find("Permission denied", 1, true))
    end)

    describe("that looks first", function()
      local answered
      local function check(exec)
        exec({ "look" })
        if type(answered) == "function" then return answered() end
        return answered, "Gone"
      end
      local function confirm(ran_with)
        app:confirm("Delete?", nil, { verb = "Delete", detail = { "old size" }, check = check,
          run = function() ran_with[1] = true return "Deleted" end })
      end

      it("starts nothing before the answer, which replaces the detail", function()
        local started = {}
        confirm(started)
        assert.truthy(draw():find("Checking…", 1, true))
        app:handle("accelerator", "d")
        assert.is_nil(started[1])
        answered = { "new size" }
        step()
        assert.truthy(draw():find("new size", 1, true))
        assert.falsy(draw():find("old size", 1, true))
        assert.falsy(draw():find("Checking…", 1, true))
        app:handle("accelerator", "d")
        assert.is_true(started[1])
      end)

      it("shows the reason and never starts after a refusal or an error", function()
        for _, case in ipairs({ { nil, "Gone" }, { function() error("Broken look", 0) end, "Broken look" } }) do
          local started = {}
          answered = case[1]
          confirm(started)
          draw()
          step()
          assert.truthy(draw():find(case[2], 1, true))
          assert.truthy(draw(30, 6):find(case[2], 1, true))
          app:handle("accelerator", "d")
          assert.is_nil(started[1])
          app:handle("quit")
        end
      end)

      it("drops an answer that comes after the dialog has closed", function()
        confirm({})
        draw()
        app:handle("quit")
        assert.equal(0, #app.pages)
        jobs[#jobs].done = true
        pass()
        assert.equal(0, #app.pages)
      end)

      it("holds the button of a batch and shows what it found beside each item", function()
        local note, started
        ui.transfer_dialog(app, { title = "Move files", verb = "&Move", source = "/a", value = "/b", icons = false,
          items = { { name = "one", note = function() return note, "warning" end } }, check = check,
          run = function() started = true return "Moved" end })
        assert.truthy(draw(90):find("Checking…", 1, true))
        app:handle("open")
        assert.is_nil(started)
        note, answered = "Changed", true
        step()
        assert.truthy(draw(90):find("one +Changed"))
        app:handle("open")
        assert.is_true(started)
      end)

      it("keeps the button of a batch disabled after a refusal", function()
        local started
        ui.transfer_dialog(app, { title = "Move files", verb = "&Move", source = "/a", value = "/b", icons = false,
          items = { { name = "one" } }, check = check, run = function() started = true return "Moved" end })
        answered = nil
        step()
        assert.truthy(draw(90):find("Gone", 1, true))
        app:handle("open")
        app:handle("accelerator", "m")
        assert.is_nil(started)
      end)
    end)

    it("closes first and calls accepted without run, as before", function()
      local pages
      app:confirm("Sure?", function() pages = #app.pages end, { verb = "Yes" })
      draw()
      app:handle("tab")
      app:handle("open")
      assert.equal(0, pages)
    end)
  end)
end)
