-- What the dialogs of a transfer read: the Files panes to choose from, the
-- contents of a folder and the members of an archive. Every answer comes when told.
-- Run with: busted (from .config/rex)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local transfer_ui = assert(loadfile(root .. "/plugins/files/transfer_ui.lua"))()

describe("The reads of a transfer", function()
  local app, transfer, jobs, later, old_rex, motion, size
  local panes, picked, opened

  local function top()
    local page = app
    while #page.pages > 0 do page = page.pages[#page.pages] end
    return page
  end
  local function draw()
    local rows = app:frame(size[1], size[2])
    for i = 1, size[2] do
      rows[i] = (rows[i] or ""):gsub("\27%[[%d;:]*m", "")
      assert.is_true(ui.width(rows[i]) <= size[1], rows[i])
    end
    return table.concat(rows, "\n")
  end
  local function has(text)
    local screen = draw()
    assert(screen:find(text, 1, true), "No " .. text .. " in\n" .. screen)
  end
  local function lacks(text)
    local screen = draw()
    assert(not screen:find(text, 1, true), text .. " in\n" .. screen)
  end
  local function poll() for _ = 1, 4 do app:poll_work(os.clock() + later) end end
  local function open_jobs()
    poll()
    local out = {}
    for _, job in ipairs(jobs) do if job:running() then out[#out + 1] = job end end
    return out
  end
  -- Answer the one read that runs. nil and a reason make it fail.
  local function answer(value, err)
    local running = open_jobs()
    assert.equal(1, #running)
    running[1].value, running[1].err, running[1].done = value, err, true
    poll()
  end
  local function quiet_for(seconds)
    for _ = 1, seconds do
      later = later + 1
      draw()
      assert.equal(0, #open_jobs())
    end
  end
  local function id(n) return ("block:00000000-0000-7000-8000-%012d"):format(n) end
  local function pane(n, path) return { id = id(n), label = "Files", loc = { path = path } } end
  local function found(...) return { panes = { ... }, own = { id = id(1), label = "Mine" } } end
  local function choose(value)
    for i, row in ipairs(top().focus.rows) do
      if (row.item.path or row.item.loc.path) == value then top().focus:select(i) return end
    end
    error("No row " .. value)
  end
  local function selected()
    local item = top().focus:current()
    return item and (item.path or item.loc.path)
  end

  before_each(function()
    old_rex, motion = rawget(_G, "rex"), ui.motion_enabled()
    ui.set_motion(false)
    jobs, later, size, picked, opened = {}, 0, { 90, 20 }, {}, {}
    local host = { exec = { start = function()
      local job = {}
      function job:running() return not self.done and not self.killed end
      function job:wait() return self end
      function job:kill() self.killed = true end
      jobs[#jobs + 1] = job
      return job
    end } }
    _G.rex = host
    local function read(exec)
      local job = exec({ "read" })
      return job.value, job.err
    end
    local fs = {
      format = function(loc) return (loc.host and "ssh://" .. loc.host or "") .. loc.path end,
      list = function(_, exec) return read(exec) end,
    }
    transfer = transfer_ui.new(ui, fs, false)
    transfer.read = read
    app = ui.app{ host = host, body = ui.label{ text = "Behind" }, hints = {} }
    function panes(on_pick)
      transfer.pick(app, "Copy to", read, on_pick or function(target, _, close, own)
        picked[#picked + 1] = target.loc.path .. " from " .. own.label
        close()
      end, function(known) opened[#opened + 1] = #known end)
    end
  end)
  after_each(function()
    _G.rex = old_rex
    ui.set_motion(motion)
  end)

  local function entry(path, kind) return { path = path, name = path:match("[^/]+$"), kind = kind or "file" } end
  local function confirm(title, members)
    transfer.confirm(app, { title = title, source = { id = id(1), label = "Mine", loc = { path = "/a" } },
      destination = { id = id(2), label = "Files", loc = { path = "/b" } }, members = members,
      jobs = { { from = { path = "/a/x" }, to = title ~= "Delete" and { path = "/b/x" } or nil, directory = true } } },
      function() error("Nothing here may write") end)
    draw()
  end
  local function contents()
    confirm("Delete")
    app:handle("down")
    app:handle("open")
  end
  local function members()
    confirm("Extract", function(_, exec) return transfer.read(exec) end)
    app:handle("members")
  end

  local readers = {
    ["the picker"] = { open = function() panes() end, first = found(pane(2, "/b"), pane(3, "/c")),
      second = found(pane(3, "/c"), pane(4, "/new")), shows = "/b", new = "/new" },
    ["the contents of a folder"] = { open = contents, first = { entry("/a/x/b"), entry("/a/x/c") },
      second = { entry("/a/x/c"), entry("/a/x/new") }, shows = "c", new = "new" },
    ["the members of an archive"] = { open = members, first = "x/b\nx/c", second = "x/c\nx/new", shows = "x/c",
      new = "x/new" },
  }
  for name, reader in pairs(readers) do
    describe("in " .. name, function()
      before_each(function() reader.open() end)

      it("happen once and again only when asked", function()
        has("Loading…")
        answer(reader.first)
        has(reader.shows)
        lacks("Loading…")
        quiet_for(120)
        app:handle("palette")
        quiet_for(30)
        app:handle("quit")
        quiet_for(30)
        app:handle("refresh")
        assert.equal(1, #open_jobs())
        has(reader.shows)
        answer(reader.second)
        has(reader.new)
      end)

      it("tell why the first one failed, and try again on Ctrl+R", function()
        answer(nil, "Rex is away")
        has("Rex is away")
        lacks("Not up to date")
        quiet_for(120)
        app:handle("refresh")
        poll()
        has("Loading…")
        lacks("Rex is away")
        answer(nil, "Rex is away")
        has("Rex is away")
        app:handle("refresh")
        answer(reader.first)
        has(reader.shows)
        lacks("Rex is away")
      end)

      it("keep what is there when a later one fails", function()
        answer(reader.first)
        app:handle("refresh")
        answer(nil, "Rex is away")
        for _, shape in ipairs({ { 90, 20 }, { 46, 10 }, { 36, 7 } }) do
          size = shape
          has("Not up to date")
          has(reader.shows)
        end
        for w = 1, 60, 7 do for h = 1, 12 do size = { w, h } draw() end end
        size = { 90, 20 }
        app:handle("refresh")
        answer(reader.first)
        lacks("Not up to date")
      end)

      it("end with the page", function()
        assert.equal(1, #open_jobs())
        app:handle("quit")
        assert.equal(0, #open_jobs())
        assert.is_true(jobs[1].killed)
        local pages = #app.pages
        jobs[1].value, jobs[1].done = reader.first, true
        poll()
        assert.equal(pages, #app.pages)
        assert.same({}, opened)
        reader.open()
        has("Loading…")
      end)
    end)
  end

  it("keep the chosen row while the others change", function()
    panes()
    answer(found(pane(2, "/b"), pane(3, "/c")))
    draw()
    choose("/c")
    app:handle("refresh")
    answer(found(pane(4, "/a"), pane(3, "/c"), pane(2, "/b")))
    assert.equal("/c", selected())
    app:handle("open")
    poll()
    assert.same({ "/c from Mine" }, picked)

    contents()
    answer({ entry("/a/x/b"), entry("/a/x/c") })
    draw()
    choose("/a/x/c")
    app:handle("refresh")
    answer({ entry("/a/x/a"), entry("/a/x/b"), entry("/a/x/c") })
    assert.equal("/a/x/c", selected())
  end)

  describe("without another pane", function()
    it("ask for a folder at once", function()
      panes()
      answer(found())
      assert.same({ 0 }, opened)
      assert.equal(0, #app.pages)
    end)

    it("do so once, never after a refresh or a failure", function()
      for _, first in ipairs({ "rows", "failure" }) do
        panes()
        if first == "rows" then answer(found(pane(2, "/b"))) else answer(nil, "Rex is away") end
        app:handle("refresh")
        answer(found())
        assert.same({}, opened)
        has("No other Files panes")
        app:handle("quit")
      end
      assert.equal(0, #app.pages)
    end)

    it("leave alone what was opened or typed meanwhile", function()
      panes()
      draw()
      app:handle("palette")
      local above = top()
      answer(found())
      assert.equal(above, top())
      assert.same({}, opened)
      app:handle("quit")
      has("No other Files panes")
      app:handle("quit")
      panes()
      draw()
      app:handle("text", "b")
      answer(found())
      assert.same({}, opened)
      assert.equal(1, #app.pages)
    end)

    it("still open one by hand, with the panes that are known", function()
      panes()
      answer(found(pane(2, "/b")))
      draw()
      app:handle("accelerator", "n")
      panes()
      draw()
      app:handle("accelerator", "n")
      assert.same({ 1, 0 }, opened)
    end)
  end)

  it("let a choice go on while the panes are read again", function()
    panes(function(target, exec, close)
      transfer.read(exec)
      picked[#picked + 1] = target.loc.path
      close()
    end)
    answer(found(pane(2, "/b")))
    draw()
    app:handle("open")
    app:handle("refresh")
    local running = open_jobs()
    assert.equal(2, #running)
    for _, job in ipairs(running) do job.value, job.done = found(), true end
    poll()
    assert.same({ "/b" }, picked)
    assert.same({}, opened)
    assert.equal(0, #app.pages)
  end)
end)
