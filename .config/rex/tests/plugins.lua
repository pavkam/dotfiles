-- Exercise real plugin controllers with a fake Rex host and in-memory data.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function check(ok, msg)
  checks = checks + 1
  assert(ok, msg or "Plugin assertion failed")
end
local function has(screen, text) check(screen:find(text, 1, true), "Missing " .. text .. " in\n" .. screen) end

local function launch(name, host, filesystem)
  local file =
    assert(io.open(root .. "/plugins/" .. name .. (name == "files" and "/browser.lua" or "/viewer.lua")))
  local source = file:read("*a")
  file:close()
  local app
  local facade = setmetatable({}, { __index = ui })
  function facade.file_view(opts)
    opts.list_dir = function(path, block)
      return host.block.call("com.superlogical.terminal", "list_dir", { path = path, block_id = block })
    end
    return ui.file_view(opts)
  end
  function facade.app(opts)
    app = ui.app(opts)
    function app:run(status) self.status = status end
    return app
  end
  host.args = { source_block = "fixture", path = "notes", store = "store" }
  host.session_id, host.block_id = "test", "viewer"
  local compile = loadstring or load
  assert(compile("local ui, rex, io = ...\n" .. source, "@" .. name))(facade, host, filesystem)
  check(app.status.app == "rex-" .. name, name)
  if app.on_tick then app:on_tick(os.time()) end
  return app
end

local function screen(app, w, h)
  w, h = w or 80, h or 18
  local lines = app:frame(w, h)
  for i = 1, h do
    lines[i] = (lines[i] or ""):gsub("\27%[[%d;]*m", "")
    assert(ui.width(lines[i]) <= w, lines[i])
  end
  return table.concat(lines, "\n")
end
local function key(app, action, y, x)
  app:handle(action, y, x)
  return screen(app)
end
local function common(app)
  for _, width in ipairs({ 1, 7, 18, 25, 33, 55, 80, 120 }) do
    screen(app, width, 2)
    screen(app, width, 8)
    screen(app, width, 18)
  end
  has(key(app, "help"), "Keyboard shortcuts")
  for _, width in ipairs({ 1, 8, 18, 23, 33, 50, 96, 120 }) do
    screen(app, width, 8)
  end
  app:handle("tab")
  check(app.help_top > 1)
  app:handle("backtab")
  check(app.help_top == 1)
  app:handle("text", "/")
  has(key(app, "text", "pane"), "Pane")
  has(key(app, "text", "xxxx"), "No matching shortcuts")
  has(key(app, "clear"), app.shortcuts[1].section)
  screen(app, 23, 6)
  key(app, "page_down")
  key(app, "help")
  check(not app.help_top and not app.closed)
end

local files = launch("files", {
  block = {
    call = function(_, method)
      assert(method == "list_dir")
      return { status = "ok", path = "/src", entries = { { name = "main.lua", file = true }, { name = "ui" } } }
    end,
  },
})
common(files)
has(key(files, "text", "ml"), "main.lua")
has(key(files, "help"), "Navigation")
files:handle("click", 1, 79)
has(key(files, "text", "edit"), "Ctrl+E")
has(key(files, "quit"), "main.lua")
check(files.body:query() == "ml")
has(key(files, "clear"), "2/2")

local notes = { { id = "a", text = "first\ncontinued" }, { id = "b", text = "second" } }
local revision, copied, pasted, deleted = 1
local blocks = {}
local notes_app = launch("notes", {
  json = { decode = function() return notes end, encode = function(edit) return edit end },
  exec = function(argv, opts)
    if argv[1] == "/usr/bin/pbcopy" then
      copied = opts.stdin
    elseif argv[4] == "edit" then
      local edit = opts.stdin
      for _, note in ipairs(notes) do
        if note.id == edit.id and note.text == edit.original then
          note.text, revision = edit.text, revision + 1
          return { ok = true }
        end
      end
      return { ok = false, stderr = "Edit conflict" }
    else
      assert(argv[4] == "delete")
      deleted = opts.stdin
      notes, revision = {}, revision + 1
    end
    return { ok = true }
  end,
  session = {
    list_blocks = function() return { blocks = blocks } end,
    focus_block = function() return {} end,
  },
  block = { call = function(_, method)
    assert(method == "modes")
    return { modes = { { number = 2004, set = true } } }
  end },
  call = function(method, args)
    assert(method == "block.event" and args.event.type == "paste")
    pasted = args.event.payload.text
    return {}
  end,
}, {
  open = function()
    return { read = function() return tostring(revision) end, close = function() end }
  end,
})
common(notes_app)
local overview = screen(notes_app)
has(overview, "\n    continued")
has(overview, "\n  second")
has(key(notes_app, "copy"), "Copied")
check(copied == "continued")
local opened = key(notes_app, "click", 2, 6)
has(opened, " first" .. string.rep(" ", 74) .. "\n" .. string.rep("─", 80) .. "\n continued")
has(opened, "F1 Keys  ↑ Title")
has(screen(notes_app, 5, 5), "2:1")
has(key(notes_app, "help"), "Keyboard shortcuts")
has(key(notes_app, "help"), "continued")
has(key(notes_app, "copy"), "Copied")
check(copied == "continued")
notes_app.body.on_copy = function(_, text) copied = text return true end
key(notes_app, "select_right")
key(notes_app, "select_right")
has(key(notes_app, "copy"), "Copied")
check(copied == "co")
key(notes_app, "cut")
check(notes_app.body.value == "first\nntinued")
key(notes_app, "undo")
check(notes_app.body:selected_text() == "co")
key(notes_app, "left")
has(key(notes_app, "paste"), "original terminal")
check(notes_app.keys.j == nil and notes_app.keys["?"] == nil)
key(notes_app, "delete")
check(not deleted)
key(notes_app, "undo")
key(notes_app, "insert", "jk?G\n")
has(key(notes_app, "copy"), "Copied")
check(copied == "jk?G\ncontinued")
blocks = {
  { placement = "placed", block_id = "viewer", window_id = "tab" },
  { placement = "placed", block_id = "fixture", window_id = "tab" },
}
has(key(notes_app, "paste"), "Pasted")
check(pasted == copied)
has(key(notes_app, "save"), "Saved")
check(notes[1].text == "first\njk?G\ncontinued")
key(notes_app, "document_start")
key(notes_app, "text", "A ")
local updated = key(notes_app, "quit")
has(updated, "A first")
has(updated, "\n    jk?G")
has(updated, "\n    continued")
check(notes[1].text == "A first\njk?G\ncontinued" and not notes_app.closed)
key(notes_app, "down")
has(key(notes_app, "copy"), "body is empty")
check(copied == "jk?G\ncontinued")
key(notes_app, "open")
notes, revision = { { id = "b", text = "Title\nsecond edited" } }, 2
notes_app:on_tick(os.time())
has(screen(notes_app), "second edited")
key(notes_app, "last")
key(notes_app, "text", " locally")
notes, revision = { { id = "b", text = "other edit" } }, revision + 1
notes_app:on_tick(os.time())
has(screen(notes_app), "second edited locally")
has(key(notes_app, "quit"), "Edit conflict")
key(notes_app, "copy")
check(copied == "second edited locally")
has(key(notes_app, "discard"), "again")
has(key(notes_app, "discard"), "other edit")
has(key(notes_app, "delete"), "Deleted")
check(deleted == "b")
has(screen(notes_app), "0/0")
has(screen(notes_app), "Add Note")
notes, revision = { { id = "c", text = "Title" } }, revision + 1
notes_app:on_tick(os.time())
has(key(notes_app, "open"), "F1 Keys  ↓ Body")
has(key(notes_app, "down"), "F1 Keys  ↑ Title")
check(notes_app.body.value == "Title")
key(notes_app, "up")
key(notes_app, "open")
check(notes_app.body.active == notes_app.body.title and notes_app.body.value == "Title")
key(notes_app, "click", 3, 1)
check(notes_app.body.active == notes_app.body.body and notes_app.body.value == "Title")
key(notes_app, "text", "body")
key(notes_app, "help")
key(notes_app, "close")
check(notes_app.closed and notes[1].text == "Title\nbody")

-- Run the registered actions without touching the user's Notes or clipboard.
do
  local actions, bindings, saved = {}, {}, {}
  local input, selection, copy_error
  local title, prompts = nil, 0
  local clip, revision, copies, reads, opens = "previous\nclipboard", 1, 0, 0, 0
  local source = { block_id = "terminal", window_id = "tab" }
  local ctx = { block_id = source.block_id, session_id = "test", client_id = "mac" }
  local host = {
    action = function(action) actions[action.name] = action.run end,
    bind = function(key, name) bindings[key] = name end,
    ui = { input = function(opts)
      if opts.title == "Note Title" then
        assert(opts.value == "Unnamed" and opts.confirm == "Save Note")
        prompts = prompts + 1
        return title, "cancelled"
      end
      assert(opts.title == "Add Note" and opts.confirm == "Next")
      return input, "cancelled"
    end },
    json = { decode = function(data) return data end },
    exec = function(argv, opts)
      if argv[1] == "python3" then
        assert(argv[2] == "store" and argv[4] == "add")
        saved[#saved + 1] = opts.stdin
        return { ok = true }
      end
      assert(argv[1] == "/usr/bin/osascript")
      local result = { revision = tostring(revision) }
      if argv[6] ~= "revision" and argv[6] ~= result.revision then
        reads, result.text = reads + 1, clip
      end
      return { ok = true, stdout = result }
    end,
    call = function(method, opts)
      assert(method == "client.perform" and opts.action == "pane.copy" and opts.block_id == source.block_id)
      copies = copies + 1
      if copy_error then return nil, copy_error end
      if selection then clip, revision = selection, revision + 1 end
      return {}
    end,
  }
  local pane = {
    find = function(_, blocks) if blocks[2] then return "notes" end end,
    open = function(_, _, args, opts)
      assert(args.source_block == source.block_id and opts.focus == false)
      opens = opens + 1
    end,
  }
  local sidebar = {
    new = function() return pane end,
    source = function() return source, { source, opens > 0 and "notes" } end,
    is_terminal = function(block) return block == source end,
  }
  local file = assert(io.open(root .. "/plugins/notes/init.lua"))
  local plugin = assert((loadstring or load)("local rex = ...\n" .. file:read("*a"), "@notes"))(host)
  file:close()
  plugin.setup{ sidebar = sidebar, store = "store", capture_key = "capture", key = "toggle" }
  check(bindings.capture == "save_note" and bindings.toggle == "open_notes")
  local capture = actions[bindings.capture]
  local ok, err = pcall(capture, ctx)
  check(not ok and err:find("Select text") and reads == 0 and #saved == 0 and opens == 0)
  check(actions.add_note(ctx) == nil)
  input = "  \t"
  check(actions.add_note(ctx) == nil and #saved == 0 and prompts == 0)
  input = "  A quick note ✓  "
  check(actions.add_note(ctx) == nil and #saved == 0 and opens == 0)
  title = "  Quick note  "
  check(actions.add_note(ctx).saved and saved[1] == "Quick note\n" .. input and reads == 0)
  title = "Unnamed"
  check(actions.add_note_from_clipboard(ctx).saved and saved[2] == "Unnamed\n" .. clip and copies == 1)
  copy_error = "Copy failed"
  check(not pcall(capture, ctx) and #saved == 2)
  copy_error, selection = nil, clip
  title = "  "
  check(capture(ctx).saved and saved[3] == "Unnamed\n" .. selection)
  selection = "new\nselection\n"
  title = "Selected"
  check(capture(ctx).saved and saved[4] == "Selected\n" .. selection)
  title = nil
  check(actions.add_note_from_clipboard(ctx) == nil and capture(ctx) == nil)
  clip = nil
  check(not pcall(actions.add_note_from_clipboard, ctx) and #saved == 4 and opens == 1 and prompts == 7)
end

local child = "worker"
local function process(pid, parent, cmd)
  return ("%d %d 2.1 4096 S 00:01 Mon Feb 01 01:02:03 2021 %s\n"):format(pid, parent, cmd)
end
local processes = launch("processes", {
  block = { call = function() return { foreground = { pid = 100 } } end },
  exec = function(cmd)
    assert(cmd[1] == "/bin/ps", "unexpected command")
    return { ok = true, stdout = process(100, 1, "root") .. process(110, 100, child) .. process(120, 110, "leaf") }
  end,
})
common(processes)
has(screen(processes), "Elapsed")
has(key(processes, "TERM"), "Select a running descendant")
has(key(processes, "right"), "2/3")
has(key(processes, "open"), "2/2")
has(key(processes, "open"), "2/3")
has(key(processes, "TERM"), "y Send TERM to 110")
key(processes, "idle")
has(screen(processes), "y Send TERM")
key(processes, "cancel")
key(processes, "KILL")
child = "replaced"
has(key(processes, "confirm"), "Process changed or exited")
processes:on_tick(os.time())
has(screen(processes), "1/3")
has(key(processes, "wheel_down", 2, 2), "3/3")
has(key(processes, "left"), "2/3")
key(processes, "TERM")
screen(processes, 9, 6)
has(key(processes, "confirm"), "Widen the pane")

local ports = launch("ports", {
  exec = function(argv)
    if argv[1] == "uname" then return { ok = true, stdout = "Linux" } end
    if argv[1] == "ss" then
      return { ok = true, stdout = "tcp LISTEN 0 1 127.0.0.1:8000 *:*\nudp UNCONN 0 1 127.0.0.1:8001 *:*\n" }
    end
    assert(argv[1] == "rex" and argv[3] == "ls", "unexpected command")
    return { ok = true, stdout = "fixture" }
  end,
  json = {
    decode = function()
      return { forwards = { { block_id = "t1", state = "active", listen = "local", connect = "fixture" } } }
    end,
  },
})
common(ports)
has(screen(ports), "127.0.0.1:8000")
has(key(ports, "tab"), "fixture")
has(key(ports, "open"), "Close local")
has(key(ports, "cancel"), "active")
has(key(ports, "click", 1, 3), "Listeners")
key(ports, "text", "/")
has(key(ports, "down"), "2/2")
has(key(ports, "text", "udp"), "1/1")
has(screen(ports, 18, 10), "8001")
has(key(ports, "help"), "Keyboard shortcuts")
has(key(ports, "help"), "udp")
has(key(ports, "open"), "Rex maps TCP")
key(ports, "clear")
key(ports, "first")
has(key(ports, "open"), "Port")
for _ = 1, 5 do
  key(ports, "text", "9")
end
has(key(ports, "open"), "65535")
key(ports, "select_all")
key(ports, "insert", "bad")
check(ports.focus.value == "99999")
key(ports, "text", "4")
check(ports.focus.value == "4")
key(ports, "undo")
key(ports, "right")
key(ports, "backspace")
has(screen(ports), "9999")
key(ports, "cancel")
has(key(ports, "backtab"), "Mappings")
has(key(ports, "tab"), "Listeners")
key(ports, "text", "s")
has(screen(ports), "↑")
print("Passed " .. checks .. " plugin checks")
