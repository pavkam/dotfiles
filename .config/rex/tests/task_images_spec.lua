-- Pictures as artifacts, from the Tasks viewer: the clipboard, pasted and dropped files, and
-- opening them again. The real viewer runs against a fake Rex host whose board is a table.
-- Nothing here reaches a clipboard, a board, Leaf or a pane.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")
local clipboard = require("dot.tools.clipboard")
local store = assert(loadfile(tasks.plugin .. "/store.lua"))(ui)

local scratch = "/tmp/opencode/task-images-spec"

local function write_file(path, bytes)
  os.execute("mkdir -p '" .. path:match("^(.*)/[^/]+$") .. "'")
  local file = assert(io.open(path, "wb"))
  file:write(bytes)
  file:close()
end
local function read_file(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local bytes = file:read("*a")
  file:close()
  return bytes
end

describe("Pictures on the board", function()
  local page, host, items, artifacts, writes, requests, drawing, revision, answer, splits, leaf, execs
  local old_getenv, old_here, read_only
  local png = "\137PNG\r\n\26\n\0\0\0\rIHDR\0\0\3 \0\0\2X\8\6\0\0\0"

  local function frame(w, h)
    w, h = w or 110, h or 30
    drawing = true
    local lines = page:frame(w, h)
    drawing = false
    for i = 1, h do lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end
  local function settle()
    for _ = 1, 6 do
      page:poll_work(os.clock() + 1)
      frame()
    end
    return frame()
  end
  local function top() return page.pages[#page.pages] or page end
  local function copy(row)
    local out = {}
    for name, value in pairs(row) do out[name] = value end
    return out
  end
  local function entry(label)
    for _, action in ipairs(ui.palette_items(page)) do
      if action.label == label then return action end
    end
  end
  local function run(label)
    local action = assert(entry(label), label)
    action.run(page)
    return settle()
  end
  local function open(select, args)
    local launch = { store = "store", source_block = "fixture", board = "local", directory = scratch .. "/repo" }
    for name, value in pairs(args or {}) do launch[name] = value end
    page = tasks.launch(ui, host, launch)
    settle()
    if select then page.focus:select_id(select) end
    return settle()
  end
  -- The task's own pane, on its Artifacts tab.
  local function artifacts_tab(args)
    local launch = { record_id = 8, record_kind = "task", collection = "artifacts" }
    for name, value in pairs(args or {}) do launch[name] = value end
    return open(nil, launch)
  end

  before_each(function()
    os.execute("rm -rf '" .. scratch .. "'")
    os.execute("mkdir -p '" .. scratch .. "/repo'")
    writes, requests, splits, execs, drawing, revision, leaf, answer, read_only = {}, {}, {}, {}, false, 1, true, nil, false
    items = {
      { id = 1, kind = "project", title = "Garden", total = 1, completed = 0, effective_status = "todo", version = 5 },
      { id = 3, kind = "lane", title = "Beds", parent = 1, project = 1, total = 1, completed = 0,
        effective_status = "todo", version = 6 },
      { id = 8, kind = "task", title = "Dig", parent = 3, lane = 3, project = 1, version = 7,
        effective_status = "todo", status = "todo" },
    }
    artifacts = {
      { id = 31, kind = "image", title = "Bed plan", location = "attachment:0123456789abcdef-plan.png",
        description = "Where the beds go", agent = "Planner", block_id = "block:planner", pane_name = "",
        attachment = { name = "0123456789abcdef-plan.png", size = 1258291, mime = "image/png", width = 800, height = 600 } },
      { id = 32, kind = "report", title = "Soil test", location = "/tmp/soil.txt", description = "",
        agent = "Planner", block_id = "block:planner", pane_name = "" },
    }
    -- What the board answers to attach_image, as a reply of the fake command.
    answer = function(request)
      local row = { id = 40 + #writes, kind = "image", title = request.title or request.name,
        location = "attachment:fedcba9876543210-" .. request.name, description = "", agent = "Planner",
        block_id = "block:planner", pane_name = "",
        attachment = { name = "fedcba9876543210-" .. request.name, size = #request.data, mime = "image/png",
          width = 800, height = 600 } }
      artifacts[#artifacts + 1] = row
      revision = revision + 1
      return { ok = true, stdout = row }
    end
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end,
        new_split = function(spec) splits[#splits + 1] = spec return { block_ids = { "block:leaf" } } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(argv, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin
        local op = type(request) == "table" and request.op
        local job, written = { argv = argv, options = options }, op == "attach_image"
        if op then requests[#requests + 1] = request end
        if not op then execs[#execs + 1] = argv end
        function job.running() return false end
        function job.kill() assert(not written, "A write must not be cancelled") end
        function job.wait()
          if op == "attach_image" then
            writes[#writes + 1] = { request = request, options = options, argv = argv }
            return answer(request)
          elseif op == "attachment" then
            return { ok = true, stdout = host.attachment_answer(request) }
          elseif op == "screen" and request.tab == "artifacts" then
            if request.limit == 1 then
              local wanted = (request.cursor or 0) + 1
              for _, row in ipairs(artifacts) do
                if row.id == wanted then
                  return { ok = true, stdout = { revision = revision, item = copy(items[3]), items = { copy(row) } } }
                end
              end
              return { ok = true, stdout = { revision = revision, item = copy(items[3]), items = {} } }
            end
            local rows = {}
            for _, row in ipairs(artifacts) do rows[#rows + 1] = copy(row) end
            return { ok = true, stdout = { revision = revision, item = copy(items[3]), items = rows, count = #rows } }
          elseif op == "screen" and request.tab == "history" and not request.id then
            return { ok = true, stdout = { revision = revision, items = {} } }
          elseif op == "screen" and request.id then
            for _, row in ipairs(items) do
              if row.id == request.id then return { ok = true, stdout = { revision = revision, item = copy(row) } } end
            end
          elseif op == "screen" then
            return { ok = true, stdout = { revision = revision, items = items } }
          elseif op == "revision" then
            return { ok = true, stdout = { revision = revision } }
          elseif argv[1] == "sh" then
            local bytes = read_file(argv[#argv])
            return { ok = bytes ~= nil, stdout = bytes and clipboard.base64_encode(bytes) or "" }
          elseif argv[1] == "install" then
            os.execute("mkdir -p '" .. argv[#argv] .. "'")
            return { ok = true, stdout = "" }
          end
          return { ok = false, stderr = "no open block has ID" }
        end
        return job
      end } }
    host.attachment_answer = function()
      return { name = "0123456789abcdef-plan.png", size = #png, mime = "image/png", data = clipboard.base64_encode(png) }
    end
    -- A clipboard that holds one picture, and a machine with or without Leaf.
    host.clipboard = { data = clipboard.base64_encode(png), mime = "image/png", size = #png }
    stub(clipboard, "read_image_base64", function()
      local held = host.clipboard
      if not held then return nil, "No image on the clipboard" end
      return held.data, held.mime, held.size
    end)
    old_getenv, old_here = os.getenv, ui.here
    os.getenv = function(name)
      if name == "XDG_CACHE_HOME" then return scratch .. "/cache" end
      return old_getenv(name)
    end
    local real = old_here()
    ui.here = function()
      return setmetatable({ which = function(_, name)
        if name == "leaf" then return leaf and "/usr/bin/leaf" or nil end
        return real:which(name)
      end }, { __index = real })
    end
    _G.rex = host
  end)

  after_each(function()
    os.getenv, ui.here = old_getenv, old_here
    clipboard.read_image_base64:revert()
    _G.rex = nil
    os.execute("rm -rf '" .. scratch .. "'")
  end)

  describe("from the clipboard", function()
    it("is offered for a project, a lane and a task, in Actions and not as a footer key", function()
      open(1)
      for _, id in ipairs({ 1, 3, 8 }) do
        page.focus:select_id(id)
        settle()
        local action = assert(entry("Attach image from clipboard"))
        assert.is_nil(action.key)
      end
      assert.not_matches("Attach image", frame())
    end)

    it("is not offered on the History tab of the board, which has no record", function()
      open(1)
      page:handle("tab")
      settle()
      assert.is_nil(entry("Attach image from clipboard"))
    end)

    it("is offered on the Artifacts tab, for the record that the tab belongs to", function()
      artifacts_tab()
      assert.is_not_nil(entry("Attach image from clipboard"))
      run("Attach image from clipboard")
      assert.are.equal(8, writes[1].request.id)
    end)

    it("reads the clipboard off the screen, sends attach_image and says what it attached", function()
      open(8)
      local action = assert(entry("Attach image from clipboard"))
      action.run(page)
      assert.are.same({}, writes)
      local screen = settle()
      assert.are.equal(1, #writes)
      local request = writes[1].request
      assert.are.equal("attach_image", request.op)
      assert.are.equal(8, request.id)
      assert.matches("^pasted%-%d%d%d%d%d%d%d%d%-%d%d%d%d%d%d%.png$", request.name)
      assert.are.equal("Pasted image", request.title)
      assert.are.equal(clipboard.base64_encode(png), request.data)
      assert.is_nil(request.images)
      -- A person at the board acts for themselves, as for the other writes of the viewer.
    assert.are.equal("--viewer", writes[1].argv[#writes[1].argv])
      assert.matches("Attached image %(" .. ("%d+ B"):gsub("%d+", "%%d+") .. ", 800x600%) to task #8", screen)
    end)

    it("shows the size the board reports", function()
      open(8)
      answer = function(request)
        return { ok = true, stdout = { id = 41, kind = "image", title = request.title,
          attachment = { name = "x-" .. request.name, size = 1258291, mime = "image/png", width = 800, height = 600 } } }
      end
      assert.matches("Attached image %(1%.2 MB, 800x600%) to task #8", run("Attach image from clipboard"))
      open(3)
      assert.matches("to lane #3", run("Attach image from clipboard"))
      open(1)
      assert.matches("to project #1", run("Attach image from clipboard"))
    end)

    it("leaves out the dimensions the board does not know", function()
      open(8)
      answer = function(request)
        return { ok = true, stdout = { id = 41, kind = "image", title = request.title,
          attachment = { name = "x-" .. request.name, size = 3000, mime = "image/webp" } } }
      end
      assert.matches("Attached image %(3 KB%) to task #8", run("Attach image from clipboard"))
    end)

    it("says Attaching… while it runs, and allows no second write until it is done", function()
      open(8)
      local hold = true
      local start = host.exec.start
      host.exec.start = function(argv, options)
        local job = start(argv, options)
        if options and type(options.stdin) == "table" and options.stdin.op == "attach_image" then
          local wait = job.wait
          function job.running() return hold end
          function job.wait() return wait() end
        end
        return job
      end
      entry("Attach image from clipboard").run(page)
      local screen = frame()
      assert.matches("Attaching…", screen)
      page:poll_work(os.clock() + 1)
      assert.matches("Attaching…", frame())
      hold = false
      assert.matches("Attached image", settle())
    end)

    it("reloads like other writes and selects the new artifact on the Artifacts tab", function()
      artifacts_tab()
      local before = #requests
      local screen = run("Attach image from clipboard")
      assert.matches("Attached image", screen)
      local reads = 0
      for i = before + 1, #requests do
        if requests[i].op == "screen" and requests[i].tab == "artifacts" and requests[i].limit ~= 1 then reads = reads + 1 end
      end
      assert.is_true(reads >= 1)
      assert.are.equal(#artifacts, 3)
      assert.are.equal(artifacts[3].id, page.focus:current().id)
      assert.matches("Pasted image", screen)
    end)

    it("says when there is no picture on the clipboard, and sends nothing", function()
      open(8)
      host.clipboard = nil
      local screen = run("Attach image from clipboard")
      assert.are.same({}, writes)
      assert.matches("No image on the clipboard", screen)
    end)

    it("says when the picture is too large, and sends nothing", function()
      open(8)
      host.clipboard.size = 20 * 1024 * 1024 + 1
      local screen = run("Attach image from clipboard")
      assert.are.same({}, writes)
      assert.matches("too large %(over 20 MiB%)", screen)
    end)

    it("shows the reason when the board refuses", function()
      open(8)
      answer = function() return { ok = false, stderr = "Not an image" } end
      assert.matches("Not an image", run("Attach image from clipboard"))
      answer = function() return { ok = true, stdout = { error = "This board holds 200 MiB of pictures already" } } end
      assert.matches("200 MiB of pictures", run("Attach image from clipboard"))
      assert.are.equal(2, #writes)
    end)
  end)

  describe("from pasted paths", function()
    local function picture(name, bytes)
      local path = scratch .. "/drop/" .. name
      write_file(path, bytes or png)
      return path
    end

    it("attaches a file whose plain path was pasted, under its own name", function()
      open(8)
      local path = picture("plan.png")
      page:handle("insert", path)
      local screen = settle()
      assert.are.equal(1, #writes)
      local request = writes[1].request
      assert.are.same({ "attach_image", 8, "plan.png", clipboard.base64_encode(png) },
        { request.op, request.id, request.name, request.data })
      assert.is_nil(request.title)
      assert.matches("Attached image .* to task #8", screen)
      -- Nothing went into the filter.
      assert.are.equal("", page.focus.query or "")
    end)

    it("takes quoted paths, escaped paths, file URLs and paths with a home folder", function()
      open(8)
      local spaced = picture("my plan.JPG")
      for _, text in ipairs({ "'" .. spaced .. "'", '"' .. spaced .. '"', (spaced:gsub(" ", "\\ ")),
          "file://" .. spaced:gsub(" ", "%%20"), "  " .. spaced .. "\n", spaced .. "\r\n" }) do
        writes = {}
        page:handle("insert", text)
        settle()
        assert.are.equal(1, #writes, text)
        assert.are.equal("my plan.JPG", writes[1].request.name)
      end
    end)

    it("attaches every file of several lines, one write each, and counts them in one notice", function()
      open(8)
      local first, second = picture("a.png"), picture("b.gif", "GIF89a....")
      answer = function(request)
        return { ok = true, stdout = { id = 41, kind = "image", title = request.name,
          attachment = { name = "x-" .. request.name, size = 1048576, mime = "image/png" } } }
      end
      page:handle("insert", first .. "\n" .. second .. "\n")
      local screen = settle()
      assert.are.equal(2, #writes)
      assert.are.same({ "a.png", "b.gif" }, { writes[1].request.name, writes[2].request.name })
      assert.matches("Attached 2 images %(2%.0 MB%) to task #8", screen)
    end)

    it("reports the files that failed, and still attaches the others", function()
      open(8)
      local good, bad = picture("good.png"), picture("bad.png", "not a picture at all")
      answer = function(request)
        if request.name == "bad.png" then return { ok = false, stderr = "Not an image" } end
        return { ok = true, stdout = { id = 41, kind = "image", title = request.name,
          attachment = { name = "x-" .. request.name, size = 100, mime = "image/png" } } }
      end
      page:handle("insert", bad .. "\n" .. good)
      local screen = settle()
      assert.are.equal(2, #writes)
      assert.matches("Attached image", screen)
      assert.matches("1 failed: bad.png: Not an image", screen)
    end)

    it("refuses a file over 20 MiB without sending it", function()
      open(8)
      local path = picture("big.png")
      -- A sparse file reads as large without the disk holding it.
      assert(os.execute("truncate -s 21M '" .. path .. "'"))
      page:handle("insert", path)
      local screen = settle()
      assert.are.same({}, writes)
      assert.matches("big.png is too large %(over 20 MiB%)", screen)
    end)

    it("attaches to the record that the Artifacts tab belongs to", function()
      artifacts_tab()
      page:handle("insert", picture("plan.png"))
      settle()
      assert.are.equal(8, writes[1].request.id)
    end)

    it("leaves any other paste as text for the filter", function()
      open(8)
      page:handle("insert", "/tmp/opencode/not-there.png")
      page:handle("insert", "dig")
      page:handle("insert", picture("notes.txt", "text"))
      settle()
      assert.are.same({}, writes)
    end)

    it("does not take a paste for a picture that is not a file, or a folder", function()
      open(8)
      page:handle("insert", scratch .. "/drop")
      page:handle("insert", picture("x.png") .. "\nnot a path")
      settle()
      assert.are.same({}, writes)
    end)

    it("asks for a record when none is selected, instead of typing the path", function()
      open(8)
      page:handle("tab")
      settle()
      local path = picture("plan.png")
      page:handle("insert", path)
      assert.matches("Select a project, lane or task", settle())
      assert.are.same({}, writes)
    end)

    it("leaves the comment editor alone: a path is text there", function()
      local path = picture("plan.png")
      page = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local",
        comment_target = { id = 8, kind = "task", title = "Dig", icon = "○", color = "text", revision = 1 } })
      settle()
      page:handle("insert", path)
      assert.matches(path, (settle():gsub("\n", "")), 1, true)
      assert.are.same({}, writes)
    end)
  end)

  describe("the Artifacts tab", function()
    it("marks a picture with the image glyph and shows its size and type where a location would be", function()
      local screen = artifacts_tab()
      assert.truthy(screen:find(ui.glyphs.image:text("unicode") .. " Bed plan", 1, true), screen)
      assert.matches("1%.2 MB, 800x600 · PNG", screen)
      assert.not_matches("attachment:0123", screen)
      assert.matches("/tmp/soil.txt", screen)
    end)

    it("still shows a picture that an older board describes without a size", function()
      artifacts[1].attachment = nil
      local screen = artifacts_tab()
      assert.matches("Bed plan", screen)
      assert.matches("attachment:0123456789abcdef%-plan.png", screen)
    end)
  end)

  describe("opening a picture", function()
    local function reader()
      artifacts_tab()
      page.focus:select_id(31)
      settle()
      page:handle("open")
      return settle()
    end

    it("reads its size, dimensions, type and author, and says how to open it", function()
      local screen = reader()
      assert.are.equal(1, #page.pages)
      for _, text in ipairs({ "Bed plan", "1%.2 MB", "800 x 600", "PNG", "image/png", "Planner",
          "Where the beds go", "Enter or O: open image" }) do
        assert.matches(text, screen)
      end
    end)

    it("offers Open image in the footer for a picture only", function()
      assert.matches("Open image", reader())
      page:handle("quit")
      page.focus:select_id(32)
      settle()
      page:handle("open")
      local screen = settle()
      assert.matches("Soil test", screen)
      assert.not_matches("Open image", screen)
      page:handle("open")
      assert.are.same({}, splits)
    end)

    it("opens the file of a board on this computer beside the viewer, without asking the board", function()
      local stored = scratch .. "/repo/.tasks/.attachments/0123456789abcdef-plan.png"
      write_file(stored, ("x"):rep(1258291))
      reader()
      local before = #requests
      page:handle("open")
      settle()
      assert.are.equal(1, #splits)
      local block = splits[1].layout.block
      assert.are.same({ "leaf", "open", stored }, block.options.command)
      assert.matches("^media%-", block.label)
      assert.are.equal("horizontal", splits[1].direction)
      for i = before + 1, #requests do assert.are_not.equal("attachment", requests[i].op) end
    end)

    it("takes the file from a folder above, where the board of the repository may be", function()
      local stored = scratch .. "/.tasks/.attachments/0123456789abcdef-plan.png"
      write_file(stored, ("x"):rep(1258291))
      reader()
      page:handle("text", "o")
      settle()
      assert.are.same({ "leaf", "open", stored }, splits[1].layout.block.options.command)
    end)

    it("fetches it from the board into the cache when the board is on another computer", function()
      local asked = {}
      host.attachment_answer = function(request)
        asked[#asked + 1] = request
        return { name = "0123456789abcdef-plan.png", size = #png, mime = "image/png", data = clipboard.base64_encode(png) }
      end
      artifacts[1].attachment.size = #png
      artifacts_tab{ board = "hub" }
      page.focus:select_id(31)
      settle()
      page:handle("open")
      settle()
      page:handle("open")
      settle()
      local cached = scratch .. "/cache/rex/tasks-attachments/0123456789abcdef-plan.png"
      assert.are.equal(1, #asked)
      assert.are.same({ "attachment", 31, 8, "hub" }, { asked[1].op, asked[1].artifact, asked[1].id, asked[1].board })
      assert.are.equal(png, read_file(cached))
      assert.are.same({ "leaf", "open", cached }, splits[1].layout.block.options.command)
      -- The same picture is in the cache now: the next open asks nobody.
      page:handle("open")
      settle()
      assert.are.equal(1, #asked)
      assert.are.equal(2, #splits)
    end)

    it("does not use the board's disk for a board it reaches over Mesh, even if a file is there", function()
      write_file(scratch .. "/repo/.tasks/.attachments/0123456789abcdef-plan.png", ("x"):rep(1258291))
      local asked = 0
      host.attachment_answer = function()
        asked = asked + 1
        return { name = "0123456789abcdef-plan.png", size = #png, mime = "image/png", data = clipboard.base64_encode(png) }
      end
      artifacts_tab{ board = "hub" }
      page.focus:select_id(31)
      settle()
      page:handle("open")
      settle()
      page:handle("open")
      settle()
      assert.are.equal(1, asked)
    end)

    it("says so when Leaf is missing, and keeps the path of the saved file", function()
      leaf = false
      artifacts_tab{ board = "hub" }
      page.focus:select_id(31)
      settle()
      page:handle("open")
      settle()
      page:handle("open")
      settle()
      local screen = frame(220, 30)
      assert.are.same({}, splits)
      assert.matches("Leaf is not installed", screen)
      assert.matches("tasks%-attachments/0123456789abcdef%-plan.png", screen)
      assert.is_not_nil(read_file(scratch .. "/cache/rex/tasks-attachments/0123456789abcdef-plan.png"))
    end)

    it("says why when the board cannot give the file", function()
      host.attachment_answer = function() return { error = "That picture is gone from the board" } end
      artifacts_tab{ board = "hub" }
      page.focus:select_id(31)
      settle()
      page:handle("open")
      settle()
      page:handle("open")
      assert.matches("gone from the board", settle())
      assert.are.same({}, splits)
    end)

    it("refuses data that does not add up, and never names a file outside the cache", function()
      host.attachment_answer = function()
        return { name = "x", size = 5, mime = "image/png", data = clipboard.base64_encode(png) }
      end
      artifacts_tab{ board = "hub" }
      page.focus:select_id(31)
      settle()
      page:handle("open")
      settle()
      page:handle("open")
      assert.matches("incomplete", settle())
      -- A board that names a file outside its folder gets no file from this computer.
      local asked = 0
      host.attachment_answer = function() asked = asked + 1 return { error = "no" } end
      artifacts[1].location = "attachment:../../etc/passwd"
      artifacts[1].attachment.name = "../../etc/passwd"
      artifacts_tab{ board = "hub" }
      page.focus:select_id(31)
      settle()
      page:handle("open")
      local screen = settle()
      assert.matches("attachment:%.%./%.%./etc/passwd", screen)
      assert.not_matches("Open image", screen)
      page:handle("open")
      settle()
      assert.are.equal(0, asked)
      assert.are.same({}, splits)
    end)
  end)

  describe("the requests", function()
    it("give a picture time to travel, and every other request the usual time", function()
      assert.are.equal(90, store.options("{}", false, 0, "attach_image").timeout)
      assert.are.equal(90, store.options("{}", true, 0, "attachment").timeout)
      assert.are.equal(20, store.options("{}", false, 0, "screen").timeout)
      assert.are.equal(24, store.options("{}", true, 0, "attach").timeout)
      assert.are.equal(20, store.options("{}", false).timeout)
      assert.are.equal(35, store.options("{}", false, 15, "wait").timeout)
    end)

    it("send the picture with the timeout of a picture", function()
      open(8)
      run("Attach image from clipboard")
      assert.are.equal(90, writes[1].options.timeout)
    end)
  end)
end)
