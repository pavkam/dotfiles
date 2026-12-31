-- A Files listing always owns the full pane. Selection and elapsed time
-- must never trigger a content read, including with old preview preferences.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local ui = dofile(root .. "/lib/ui.lua")
local commander = dofile(root .. "/plugins/files/commander.lua")
local real_time = os.time
local now = 1751328000
os.time = function() return now end
for _, host in ipairs({ false, "test-host" }) do
  local start = { host = host or nil, path = "/work" }
  local reads, opens = 0, {}
  local entries = {}
  local function add(name, kind, mode, age)
    entries[#entries + 1] = { name = name, path = start.path .. "/" .. name, kind = kind, mode = mode,
      size = 2048, mtime = now - age, is_dir = kind == "directory" }
  end
  add("folder", "directory", "drwxr-xr-x", 3 * 86400)
  add("alpha", "file", "-rw-r--r--", 59)
  add("bravo", "file", "-rwsr-Sr-t", 300)
  add("link", "link", "lrwxrwxrwx", 7200)
  local fs = {
    list = function(loc)
      assert(loc.host == start.host and loc.path == start.path)
      reads = reads + 1
      return entries
    end,
    format = function(loc) return (loc.host and "ssh://" .. loc.host or "") .. loc.path end,
  }
  local prefs = ui.preferences("files", false)
  prefs:set("files_details", true)
  local app, panel = commander.new(ui, fs, {}, {
    preferences = prefs, start = start, icons = false,
    host = { exec = { start = function() error("Unexpected read") end } },
    open = function(action, loc)
      assert(action == "info" and loc.host == start.host)
      opens[#opens + 1] = loc.path
      return true
    end,
  })
  app:poll_work() -- the first pass reads the folder
  local function draw(width)
    local rows, plain = app:frame(width, 24), {}
    for i, row in ipairs(rows) do
      plain[i] = row:gsub("\27%[[%d;]*m", "")
      assert(ui.width(plain[i]) <= width, plain[i])
    end
    assert(app.body[2] == app.focus and not app.on_paint and reads == 1)
    return plain, rows
  end
  for _, width in ipairs({ 46, 80, 119, 120, 220, 42, 140 }) do
    local plain, rows = draw(width)
    assert(not table.concat(plain):find("│", 1, true))
    if width < 80 then
      assert(plain[3]:match("2 KiB$"))
    else
      for i, age in ipairs({ "3d ago", "just now", "5m ago", "2h ago" }) do
        local row = plain[i + 1]
        assert(row:sub(-22) == entries[i].mode .. ("  %10s"):format(age), row)
      end
      for _, ink in ipairs({ "success", "warning", "danger", "accent" }) do
        assert(rows[2]:find(ui.style(ink) .. ";" .. ui.theme.selection, 1, true), rows[2])
      end
      assert(rows[4]:find(ui.paint(ui.style("special"), "s"), 1, true))
    end
  end
  app:handle("down")
  draw(140)
  assert(not app:on_tick(now))
  now = now + 1
  assert(app:on_tick(now) and draw(140)[3]:match("1m ago$"))
  assert(app.focus:current().name == "alpha" and entries[2].mtime == now - 60)
  assert(not app:on_tick(now))
  for _, raw in ipairs({ "F1", "OP", "[P", "[11~", "[57364u" }) do assert(app:binding(raw) == "palette") end
  app:handle(app:binding("\4"))
  assert(opens[1] == "/work/alpha" and prefs:get("files_details"))
  app:handle("up")
  app:handle(app:binding("[100;5u"))
  assert(opens[2] == "/work/folder")
  app:handle("palette")
  app:frame(120, 24)
  app:handle("insert", "Details")
  app:frame(120, 24)
  app:handle("open")
  assert(opens[3] == "/work/folder" and #app.pages == 0)
  assert(app.focus:current().name == "folder" and reads == 1)
  assert(panel.loc.host == start.host and panel.loc.path == start.path)
end
os.time = real_time
print("Full-width local and remote listings, permission colors, age refresh and separate Details passed")
