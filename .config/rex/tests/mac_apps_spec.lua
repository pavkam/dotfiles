-- Run from .config/rex with busted tests/mac_apps_spec.lua.
local json = require("tests.support.json")
local ui = dofile("lib/ui.lua")
ui.set_motion(false)
ui.mac = true
local picker = assert(loadfile("plugins/mac_apps/picker.lua"))(ui)
local live = assert(loadfile("plugins/mac_apps/live.lua"))(ui)
local login = assert(loadfile("plugins/mac_apps/login.lua"))(ui)
local windows = {
  { id = 42, pid = 123, name = "TextEdit", title = "Draft" },
  { id = 48, pid = 123, name = "TextEdit", title = "Report" },
  { id = 51, pid = 124, name = "Preview", title = "Cover" },
}
local catalog = {
  { name = "Calculator", path = "/Applications/Calculator.app" },
  { name = "TextEdit", path = "/Applications/TextEdit.app" },
}

local function make(state, recent)
  local calls = {}
  state.apps = state.apps or catalog
  local host = { json = json, exec = function(argv, opts)
    calls[#calls + 1] = argv
    if argv[1] == "test-clipboard" then calls.copied = opts.stdin return { ok = true } end
    local op = argv[2]
    if op == "prepare" then return { ok = true, stdout = "Studio Mac\n" } end
    if op == "list" and state.error then return { ok = false, stderr = state.error } end
    if op == "launch" and state.opened then
      state.windows = state.opened
      return { ok = true, stdout = json.encode({ windows = state.opened, screen = true, control = state.control }) }
    end
    local data = op == "list" and state
      or op == "launch" and { windows = { { id = 12, pid = 76, name = "Calculator" } },
        screen = true, control = state.control } or {}
    return { ok = true, stdout = json.encode(data) }
  end }
  local app = picker.new(host, "adapter", recent or {}, nil, "desktop")
  app:refresh("initial")
  return app, calls
end
local function draw(page, w, h)
  local frame = page:frame(w or 46, h or 20)
  local result = {}
  for i = 1, h or 20 do
    local text = (frame[i] or ""):gsub("\27%[[0-9;]*m", "")
    assert.is_true(ui.width(text) <= (w or 46), text)
    result[i] = text
  end
  return result, table.concat(result, "\n")
end
local function find(lines, match)
  for i, line in ipairs(lines) do if line:find(match, 1, true) then return i end end
  error("Missing " .. match .. "\n" .. table.concat(lines, "\n"))
end

describe("Mac Apps picker", function()
  it("uses the chosen window of a process at each size", function()
    for _, width in ipairs({ 32, 46, 90, 164 }) do
      local app = make({ screen = true, control = true, windows = windows })
      local lines = draw(app, width)
      find(lines, "Draft")
      local row = find(lines, "Report")
      app:handle("click", row, 4)
      app:handle("release", row, 4)
      assert.same(48, app.chosen.id)
      assert.same(123, app.chosen.pid)
      assert.is_true(app.closed)
    end
  end)
  it("filters both fields and clears before closing", function()
    local app = make({ screen = true, control = true, windows = windows })
    draw(app)
    app:handle("insert", "report")
    local lines, text = draw(app)
    find(lines, "Report")
    assert.is_nil(text:find("Draft", 1, true))
    app:handle("quit")
    assert.is_nil(app.closed)
    app:handle("down")
    app:handle("open")
    assert.same(48, app.chosen.id)
  end)
  it("makes launch explicit and never launches on text input", function()
    local app, calls = make({ screen = true, control = true, windows = windows })
    local _, before = draw(app)
    assert.is_true(before:find("Open windows", 1, true) < before:find("Launch", 1, true))
    assert.is_truthy(before:find("Calculator", 1, true))
    app:handle("insert", "calc")
    local lines = draw(app)
    find(lines, "Launch")
    find(lines, "Calculator")
    assert.same(1, #calls)
    app:handle("open")
    assert.same({ "adapter", "launch", catalog[1].path }, calls[2])
    assert.same(12, app.chosen.id)
    assert.is_true(app.chosen.control)
  end)
  it("cancels a refresh that could overwrite a pending launch", function()
    local app = make({ screen = true, control = true, windows = {} })
    local jobs = {}
    app.host.exec = { start = function(argv)
      local job = { op = argv[2] }
      function job:running() return not self.done end
      function job:kill() self.killed, self.done = true, true end
      function job:wait()
        if self.op == "list" then return { ok = false, stderr = "Unavailable" } end
        return { ok = true, stdout = json.encode({ windows = { windows[1] }, screen = true, control = false }) }
      end
      jobs[#jobs + 1] = job
      return job
    end }
    draw(app)
    app:refresh()
    app:handle("open")
    assert.is_true(jobs[1].killed)
    assert.same("launch", jobs[2].op)
    jobs[2].done = true
    app:poll_named()
    assert.same(42, app.chosen.id)
    assert.is_false(app.chosen.control)
  end)
  it("distinguishes installed copies and only hides the open bundle", function()
    local home = { name = "Twin", path = "home/Twin.app", location = "Home" }
    local system = { name = "Twin", path = "/Applications/Twin.app", location = "Mac" }
    local state = { windows = {}, apps = { home, system }, screen = true, control = true }
    local app = make(state)
    local lines = draw(app, 24)
    find(lines, "Twin")
    find(lines, "Home")
    assert.is_truthy(table.concat(lines, "\n"):match("Twin +Mac"))
    state.windows = { { name = "Twin", title = "Open", pid = 123, id = 2, bundle = system.path } }
    local rows = picker.items(state, {})
    assert.same(2, #rows)
    assert.same(home.path, rows[2].path)
  end)
  it("resolves F3 using the current permission and title after a grant", function()
    local state = { screen = true, control = false, windows = windows }
    local app = make(state, { "123:42" })
    draw(app)
    state.control = true
    state.windows = { { id = 42, pid = 123, name = "TextEdit", title = "Saved" }, windows[2] }
    app:refresh()
    app:handle("insert", "Report")
    draw(app)
    app:handle("open")
    assert.same(48, app.chosen.id)
    assert.same(42, app.previous.id)
    assert.same("Saved", app.previous.title)
    assert.is_true(app.previous.control)
  end)
  it("keeps the identifying title prefix and extension in narrow panes", function()
    local title = " - 2026 quarterly planning document.pdf"
    local items = { { name = "Preview", title = "Alpha" .. title, pid = 10, id = 1 },
                    { name = "Preview", title = "Bravo" .. title, pid = 10, id = 2 } }
    local app = make({ windows = items, screen = true, control = true })
    local lines = draw(app, 36)
    for i, prefix in ipairs({ "Alpha", "Bravo" }) do
      local row = find(lines, prefix)
      assert.is_truthy(lines[row]:find(".pdf", 1, true))
      local page = live.page({}, items[i], nil, function() end)
      local frame = draw(page, 36)
      find(frame, prefix)
      find(frame, ".pdf")
    end
  end)
  it("offers a choice when a newly launched app opens several windows", function()
    local app = make({ screen = true, control = true, windows = {}, opened = { windows[1], windows[2] } })
    draw(app)
    app:handle("open")
    local lines = draw(app)
    find(lines, "Draft")
    find(lines, "Report")
    assert.is_nil(app.chosen)
    app:handle("down")
    app:handle("open")
    assert.same(48, app.chosen.id)
  end)
  it("keeps live matches first and disambiguates duplicates without writing history", function()
    local same = { windows[1], { id = 99, pid = 123, name = "TextEdit", title = "Draft" } }
    local rows = picker.items({ screen = true, control = true, windows = same, apps = catalog },
      { "123:99", "123:57" })
    assert.same(99, rows[1].id)
    assert.is_true(rows[1].number and rows[2].number)
    assert.same("window", rows[2].kind)
    assert.same("Calculator", rows[3].label)
    assert.same(3, #rows)
  end)
  it("keeps stable selection across reordering and sanitizes titles", function()
    local state = { screen = true, control = true, windows = windows }
    local app = make(state)
    draw(app)
    app:handle("down")
    state.windows = { { id = 2, pid = 3, name = "Test", title = "\27]52;abc\7" }, windows[1], windows[2] }
    app:refresh()
    local _, text = draw(app)
    assert.is_nil(text:find("\27", 1, true))
    app:handle("open")
    assert.same(48, app.chosen.id)
  end)
  it("distinguishes long titles and copies the full safe name", function()
    local name = "Long document name · 秋"
    local title = string.rep("x", 80) .. "\27]52;title\7"
    local state = { windows = { { id = 1, pid = 123, name = name, title = title .. "版 A" },
      { id = 2, pid = 123, name = name, title = title .. "版 B" } }, screen = true, control = true }
    local app, calls = make(state)
    for _, width in ipairs({ 24, 32, 46, 90, 164 }) do
      local lines, text = draw(app, width)
      find(lines, "版 A")
      find(lines, "版 B")
      assert.is_nil(text:find("\27", 1, true))
    end
    local writer = ui.clipboard_writer
    ui.clipboard_writer = function() return { "test-clipboard" } end
    app:handle("down")
    app:handle("copy_name")
    ui.clipboard_writer = writer
    assert.same(name .. " · " .. ui.display(title) .. "版 B", calls.copied)
  end)
  it("gives a way out of empty results, missing access and errors", function()
    local denied, calls = make({ screen = false, control = false, windows = {} })
    find(draw(denied), "Screen Recording")
    assert.same(1, #calls)
    denied:handle("open")
    assert.same("screen", calls[2][2])
    local view = make({ screen = true, control = false, windows = windows })
    find(draw(view), "View only")
    view:handle("insert", "unknown")
    find(draw(view), "No matching")
    view:handle("quit")
    view:handle("open")
    assert.is_false(view.chosen.control)
    local failed = make({ error = "Adapter unavailable" })
    find(draw(failed), "Adapter unavailable")
  end)
end)

describe("Mac Apps live controls", function()
  local function session(control)
    local input = {}
    local function send(cmd) input[#input + 1] = cmd end
    local page = live.page({}, { name = "Preview", title = "Cover", control = control }, windows[2], send)
    draw(page)
    page.viewport = { top = 2, rows = 18 }
    return page, input, send
  end
  it("switches with Esc, F3 and a click on the visible footer at phone width", function()
    for _, action in ipairs({ "quit", "previous", "footer" }) do
      local page, events, send = session(true)
      local lines = draw(page)
      find(lines, "Apps")
      if action == "footer" then
        local col = ui.width(assert(lines[20]:match("^(.-)Apps"))) + 1
        live.pointer(page, send, { button = 0, col = col, row = 20 }, 8, 16, false)
      else page:handle(action) end
      assert.is_true(page.closed)
      assert.same(0, #events)
      if action == "previous" then assert.same(windows[2], page.next) end
    end
  end)
  it("keeps Apps clickable at small sizes and suppresses view-only events", function()
    for _, width in ipairs({ 20, 24, 32, 36, 46 }) do
      local page, events, send = session(false)
      local lines = draw(page, width, 12)
      find(lines, "View only")
      local row = find(lines, "Apps")
      local col = ui.width(assert(lines[row]:match("^(.-)Apps"))) + 1
      page.viewport = { top = 2, rows = row - 2 }
      live.pointer(page, send, { button = 0, col = 4, row = 3 }, 8, 16, false)
      live.pointer(page, send, { button = 0, col = 4, row = 3, up = true }, 8, 16, false)
      live.pointer(page, send, { button = 0, col = col, row = row }, 8, 16, false)
      assert.is_true(page.closed)
      assert.same({}, events)
    end
  end)
  it("uses true pixels and cell centres, including the release outside the viewport", function()
    local page, events, send = session(true)
    live.pointer(page, send, { button = 0, col = 20, row = 42 }, 8, 16, true)
    live.pointer(page, send, { button = 32, col = 5, row = 9 }, 8, 16, false)
    live.pointer(page, send, { button = 0, col = 5, row = 20, up = true }, 8, 16, false)
    assert.same({ op = "down", button = 0, x = 19.5, y = 41.5 }, events[1])
    assert.same({ op = "down", button = 32, x = 36, y = 136 }, events[2])
    assert.same("up", events[3].op)
  end)
  it("keeps palette keys, clicks, and pasted terminal input away from the app", function()
    local page, events, send = session(true)
    page:handle("insert", "\27[<0;10;20M")
    page:handle(page:binding("\16"))
    assert.same(1, #page.pages)
    draw(page)
    page:handle("text", "z")
    live.pointer(page, send, { button = 0, col = 4, row = 2 }, 8, 16, false)
    assert.same(0, #events)
  end)
  it("drops a stale wheel report if the pane resizes during input", function()
    local old_full_screen, old_render, old_input = ui.full_screen, ui.render, ui.input
    local calls = {}
    local size = { columns = 46, rows = 20, cell_width_px = 10, cell_height_px = 20 }
    local host = { json = json, block = { call = function(_, op)
      if op == "size" then return size end
      return { modes = { { number = 1016 } } }
    end }, exec = { start = function()
      return { running = function() return true end, close_stdin = function() end,
        write = function(_, text) calls[#calls + 1] = json.decode(text) return true end,
        wait = function() return { ok = true } end }
    end } }
    ui.full_screen = function(_, _, run) run() end
    ui.render = function() end
    ui.input = function(_, opts)
      return function()
        if size.columns == 24 then return "quit" end
        size = { columns = 24, rows = 20, cell_width_px = 9, cell_height_px = 18 }
        return opts.mouse(65, 95, 155, false)
      end
    end
    local ok, err = pcall(live.run, host, "adapter", {}, { name = "Test", id = 1, pid = 2, control = true })
    ui.full_screen, ui.render, ui.input = old_full_screen, old_render, old_input
    assert.is_true(ok, tostring(err))
    assert.same(2, #calls)
    assert.same(46, calls[1].viewport.columns)
    assert.same(24, calls[2].viewport.columns)
  end)
  it("sends text and navigation only in control mode", function()
    for _, enabled in ipairs({ true, false }) do
      local page, events = session(enabled)
      page:handle("text", "à")
      page:handle("right")
      page:handle("open")
      assert.same(enabled and 3 or 0, #events)
      if enabled then
        assert.same("à", events[1].text)
        assert.same("right", events[2].key)
        assert.same("enter", events[3].key)
      end
    end
  end)
  it("can request a new frame and send an Escape from Actions", function()
    local page, events = session(true)
    page:handle(page:binding("\18"))
    page:handle(page:binding("OP"))
    draw(page)
    page:handle("insert", "Send Escape")
    draw(page)
    page:handle("open")
    assert.same({ { op = "refresh" }, { op = "key", key = "escape" } }, events)
    assert.is_false(not not page.closed)
  end)
  it("keeps the normal mouse decoder unless explicitly overridden", function()
    local original, bytes = io.read, "\27[<0;3;4M\27[<2;23;45m"
    io.read = function() local c = bytes:sub(1, 1) bytes = bytes:sub(2) return c ~= "" and c or nil end
    local ok, err = pcall(function()
      local read = ui.input({}, {})
      assert.same({ "click", 4, 3 }, { read() })
      read = ui.input({}, { mouse = function(...) return ... end })
      assert.same({ 2, 45, 23, true }, { read() })
    end)
    io.read = original
    assert.is_true(ok, err)
  end)
end)

describe("Mac Apps remote desktop", function()
  local desktop = { name = "Remote desktop", desktop = true, machine = "Studio Mac", control = true }
  it("can open Screen Sharing before or without any visible window", function()
    for _, state in ipairs({ { error = "Cannot list windows" }, { screen = false }, { screen = true } }) do
      for _, width in ipairs({ 20, 32, 90 }) do
        local app, calls = make(state)
        local lines = draw(app, width, 14)
        local row = find(lines, "F5 Remote")
        if width == 32 then app:handle(app:binding("[15~")) else app:handle("click", row, 8) end
        assert.same({ "desktop", "prepare" }, calls[2])
        assert.same(desktop, app.chosen)
        assert.is_true(app.closed)
      end
    end
  end)
  it("cancels a stalled list before starting remote sign-in", function()
    local jobs = {}
    local app = picker.new({ json = json, exec = { start = function(argv)
      local job = { op = argv[2] }
      function job:running() return not self.done end
      function job:kill() self.killed, self.done = true, true end
      function job:wait() return { ok = true, stdout = "Studio\27]52;title\7\n" } end
      jobs[#jobs + 1] = job
      return job
    end } }, "adapter", {}, nil, "desktop")
    app:refresh("initial")
    draw(app)
    app:handle("remote")
    app:handle("remote")
    assert.is_true(jobs[1].killed)
    assert.same("prepare", jobs[2].op)
    assert.same(2, #jobs)
    jobs[2].done = true
    app:poll_named()
    assert.same("Studio?]52;title?", app.chosen.machine)
  end)
  it("keeps Disconnect and Spotlight clickable at phone widths", function()
    for _, width in ipairs({ 20, 22, 24, 28, 32, 36, 90 }) do
      local events = {}
      local function send(command) events[#events + 1] = command end
      local page = live.page({}, desktop, nil, send)
      local lines = draw(page, width, 12)
      find(lines, "Remote desktop")
      page.viewport = { top = 2, rows = page.footer_offset - 1 }
      local function tap(label)
        local row = find(lines, label)
        local col = ui.width(assert(lines[row]:match("^(.-)" .. label))) + 1
        live.pointer(page, send, { col = col, row = row, button = 0 }, 8, 16, false)
      end
      tap("Spotlight")
      page:handle(page:binding("OR"))
      page:handle("window")
      tap("Disconnect")
      assert.same({ { op = "key", key = "spotlight" }, { op = "key", key = "previous" },
        { op = "key", key = "window" } }, events)
      assert.is_true(page.closed)
    end
  end)

  local function interact(bytes, width, height, resize_at)
    local read, render, full_screen = io.read, ui.render, ui.full_screen
    local output, writes, calls = {}, {}, {}
    local host = { json = json, block = { call = function(_, op)
      if op == "size" then return { columns = width or 36, rows = height or 15, cell_width_px = 10, cell_height_px = 20 } end
      return { modes = { { number = 1016 } } }
    end }, exec = { start = function(argv, opts)
      calls[#calls + 1] = { argv, opts }
      return { running = function() return #writes < 2 end,
        write = function(_, data) writes[#writes + 1] = json.decode(data) return true end,
        close_stdin = function() end, wait = function() return { ok = true } end }
    end } }
    ui.full_screen = function(_, _, run) run() end
    ui.render = function(frame) for _, row in pairs(frame) do output[#output + 1] = row end end
    io.read = function()
      if bytes == "" then return end
      local byte = bytes:sub(1, 1)
      bytes = bytes:sub(2)
      if resize_at == byte then width, resize_at = (width or 36) + 1, nil end
      return byte
    end
    local ok, err = pcall(live.run, host, "desktop", {}, desktop, nil, login)
    io.read, ui.render, ui.full_screen = read, render, full_screen
    assert.is_true(ok, tostring(err))
    assert.same("", bytes)
    local rendered = table.concat(output, "\n")
    assert.is_nil(rendered:find("sample-private", 1, true))
    assert.is_nil(rendered:find("leftover", 1, true))
    return calls, writes, rendered
  end

  it("submits once through stdin, clears pending text and never renders the secret", function()
    local calls, writes, text = interact("\tguest\13sample-privateà\127\13leftover\27[200~tail\27[201~")
    assert.same({ { { "desktop", "stream" }, { stdin = true } } }, calls)
    assert.same({ account = "guest", password = "sample-private" }, writes[1])
    assert.same(2, #writes)
    assert.same("layout", writes[2].op)
    assert.is_nil(writes[2].chrome:find("sample-private", 1, true))
    assert.is_truthy(text:find("••••••", 1, true))
  end)
  it("accepts a single-line paste and erases rejected paste in full", function()
    local _, writes, text = interact("\27[200~sample-private\nbad\27[201~\13\27[200~test-value\27[201~\13")
    assert.same({ account = "", password = "test-value" }, writes[1])
    assert.is_truthy(text:find("Check the input", 1, true))
    assert.is_truthy(text:find("Enter a password", 1, true))
  end)
  it("discards queued input on cancel without starting the native client", function()
    local calls, writes = interact("sample-private\27[27uleftover\27[200~tail\27[201~")
    assert.same({}, calls)
    assert.same({}, writes)
  end)

  it("recognizes plain and modified CSI-u Tab before any password text", function()
    for _, tab in ipairs({ "\27[9u", "\27[9;2u", "\27[9;1u", "\27[Z" }) do
      local _, writes = interact("\tguest" .. tab .. "sample-private\13")
      assert.same({ account = "guest", password = "sample-private" }, writes[1])
    end
  end)

  it("keeps Enter moving from Account to Password during resize, but never submits stale input", function()
    local _, writes = interact("\tguest\13sample-private\13", 36, 15, "\13")
    assert.same({ account = "guest", password = "sample-private" }, writes[1])
    local calls = interact("sample-private\13\3", 36, 15, "\13")
    assert.same({}, calls)
  end)

  it("does not print a password after a field tap races with a resize", function()
    local _, writes = interact("\tguest\27[<0;100;90Msample-private\13", 36, 15, "M")
    assert.same({ account = "guest", password = "sample-private" }, writes[1])
  end)

  it("requires the Mac name and both fields on screen before sign-in", function()
    local calls, _, text = interact("sample-private\13\3", 20, 5)
    assert.same({}, calls)
    assert.is_truthy(text:find("Enlarge", 1, true))
    local _, writes, visible = interact("sample-private\13", 20, 7)
    assert.same({ account = "", password = "sample-private" }, writes[1])
    for _, label in ipairs({ "Studio Mac", "User", "Password", "Sign in", "Cancel" }) do
      assert.is_truthy(visible:find(label, 1, true), label)
    end
  end)

  it("wraps recovery steps next to the Remote button", function()
    local host = { json = json, exec = function(argv)
      if argv[2] == "prepare" then return { ok = false, stderr = "Check Screen Sharing on this Mac." } end
      return { ok = true, stdout = json.encode({ screen = false, control = false }) }
    end }
    local app = picker.new(host, "adapter", {}, "Use a different Mac user for a private desktop.", "desktop")
    app:refresh("initial")
    for _, height in ipairs({ 14, 8, 9, 10, 11, 12 }) do
      local _, refusal = draw(app, 20, height)
      assert.is_truthy(refusal:gsub("%s+", " "):find("Use a different Mac user for a private desktop.", 1, true), refusal)
    end
    app:handle("remote")
    for _, height in ipairs({ 14, 8, 9, 10, 11, 12 }) do
      local _, disabled = draw(app, 20, height)
      assert.is_truthy(disabled:gsub("%s+", " "):find("Check Screen Sharing on this Mac.", 1, true), disabled)
    end
  end)
end)
