-- Run under Rex, Lua 5.1+ or LuaJIT, without changing a terminal or any files.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function eq(actual, expected, context)
  checks = checks + 1
  assert(
    actual == expected,
    (context or "check") .. " expected " .. tostring(expected) .. ", got " .. tostring(actual)
  )
end
local function plain(line) return (line:gsub("\27%[[%d;]*m", "")) end
local function fits(node, w, h)
  local lines = node:draw(w, h, true)
  assert(#lines <= h, "too many rows")
  for _, line in ipairs(lines) do
    eq(ui.width(plain(line)), w, plain(line))
    assert(not plain(line):find("\27", 1, true))
  end
end

eq(ui.width("a界é"), 4)
eq(ui.width("👍🏻"), 2)
eq(ui.style({ fg = 202, bg = "#02010a", bold = true }), "1;38;5;202;48;2;2;1;10")
eq(ui.style("#ffcc00"), "38;2;255;204;0")
eq(pcall(ui.style, "36mBAD"), false)
eq(plain(ui.line(9, { { "ab", "success" }, { "界", "info" } })), "ab界     ")
eq(plain(ui.line(4, { "abcdef" })), "abc…")
eq(plain(ui.line(4, { "x" }, { align = "right" })), "   x")
eq(plain(ui.line(5, { "a\27[2J" })), "a?[2J")
ui.set_theme { selection = { bg = 27 }, accent = "#88ff44" }
eq(ui.selection.background, "48;5;27")
eq(ui.style("accent"), "38;2;136;255;68")
ui.set_theme()
eq(ui.selection.background, "100")

local calls = 0
local button = ui.button { label = "Save", on_press = function() calls = calls + 1 end }
local skip = ui.button { label = "Disabled", disabled = true, on_press = function() error("disabled button") end }
local check = ui.checkbox { label = "Icons" }
local field = ui.field { prefix = "⌕ ", placeholder = "type" }
local select = ui.selector { items = { "First", "Second", "Third" } }
local box = ui.app {
  body = ui.column { ui.row { height = 1, gap = 1, button, skip, check }, field, select },
  shortcuts = { { "↑↓", "Move through the rows of a list" } },
  hints = { ui.keys_hint },
}
box:frame(32, 8)
eq(box.focus, button)
box:handle("open")
eq(calls, 1)
box:handle("tab")
eq(box.focus, check)
box:handle("text", " ")
eq(check.checked, true)
box:handle("tab")
box:handle("text", "λ")
box:handle("text", "界")
box:handle("left")
box:handle("text", "x")
eq(field.value, "λx界")
box:handle("delete")
box:handle("backspace")
eq(field.value, "λ")
box:handle("clear")
eq(field.value, "")
box:handle("click", 3, 10)
eq(select:current(), "Second")
box:handle("left")
eq(select.index, 1)
box:handle("backtab")
eq(box.focus, field)
box:handle("click", 1, 3)
eq(calls, 2)
box:handle("click", 1, 14)
eq(calls, 2)
box:handle("help")
box:frame(20, 6)
box:handle("quit")
eq(box.help_top, nil)
eq(box.focus, button)
box:confirm("Continue?", function() calls = calls + 1 end)
box:frame(32, 9)
box:handle("open")
eq(calls, 2)
eq(#box.pages, 0)
box:confirm("Continue?", function() calls = calls + 1 end)
box:frame(32, 9)
box:handle("tab")
box:handle("open")
eq(calls, 3)
eq(#box.pages, 0)

local editor = ui.editor { title_line = true, value = "Title\r\n界λ\r\nend" }
fits(editor, 12, 6)
editor:handle("click", 3, 3)
eq(editor:counter(), "2:3")
editor:handle("backspace")
eq(editor.value, "Title\r\nλ\r\nend")
editor:handle("left")
eq(editor.cursor, 5)
editor:handle("delete")
eq(editor.value, "Titleλ\r\nend")
editor:handle("undo")
editor:handle("right")
editor:handle("open")
eq(editor.value, "Title\r\n\r\nλ\r\nend")
editor:handle("insert", "β\nbody")
editor:handle("undo")
editor:handle("undo")
editor:handle("undo")
eq(editor.value, "Title\r\n界λ\r\nend")
editor:set("Title\none\ntwo\nthree\nfour\nfive")
editor:handle("document_end")
local last = editor:draw(12, 4, true)
eq(plain(last[1]), "Title       ")
eq(plain(last[4]), "five        ")
editor:handle("first")
editor:handle("page_up")
eq(editor:counter(), "4:1")
editor:set("ab界cd\t123456\nx\27[2J")
for _, w in ipairs({ 1, 2, 5, 10, 60 }) do
  for _, h in ipairs({ 1, 2, 6 }) do fits(editor, w, h) end
end
editor:set("abcde")
editor:draw(4, 4, true)
editor:handle("down")
eq(editor.cursor, 3)
editor:handle("last")
eq(editor.cursor, 5)
editor:handle("backspace")
eq(editor.value, "abcd")

-- Both edit controls operate on the same half-open UTF-8 range.
for _, control in ipairs({ ui.field { prefix = "› " }, ui.editor {} }) do
  local copied, changes = nil, 0
  control.on_copy = function(_, text) copied = text return true end
  control.on_change = function() changes = changes + 1 end
  control:set("aλ界b", 1)
  local panel = ui.app { body = control }
  panel:frame(18, 5)
  local function stroke(raw) panel:handle(assert(ui.edit_key(control, raw))) end
  stroke("[1;2C")
  stroke("[1;2C")
  eq(control:selected_text(), "λ界")
  eq(changes, 0)
  eq(control:draw(18, 4, true)[1]:find(ui.style("text_selection") .. "mλ界", 1, true) ~= nil, true)
  stroke("[99;5u")
  eq(copied, "λ界")
  eq(control.value, "aλ界b")
  panel:handle("left")
  eq(control.cursor, 1)
  eq(control:selected_text(), nil)
  eq(ui.edit_key(control, "\3"), nil)
  panel:handle("last")
  stroke("[1;2D")
  stroke("[1;2D")
  eq(control:selected_text(), "界b")
  panel:handle("backspace")
  eq(control.value, "aλ")
  eq(changes, 1)
  stroke("\26")
  eq(control:selected_text(), "界b")
  panel:handle("delete")
  eq(control.value, "aλ")
  stroke("[122;9u")
  panel:handle("text", "β")
  eq(control.value, "aλβ")
  stroke("\1")
  panel:handle("insert", "first\r\nsecond")
  eq(control.value, control.single_line and "first second" or "first\r\nsecond")
  stroke("[97;9u")
  stroke("[120;5u")
  eq(copied, control.single_line and "first second" or "first\r\nsecond")
  eq(control.value, "")
  stroke("\26")
  control.on_copy = function() return false, "Unavailable" end
  stroke("\24")
  eq(panel.edit_notice, "Unavailable")
  eq(control:selected_text(), copied)
  panel:handle("backspace")
  eq(control.value, "")
  eq(control.cursor, 0)
  control:set("https://example.org/path")
  panel:handle("document_end")
  stroke("[1;4D")
  eq(control:selected_text(), "path")
  stroke("[1;2C")
  eq(control:selected_text(), "ath")
  panel:handle("right")
  eq(control.cursor, #control.value)
  stroke("[1;6H")
  eq(control:selected_text(), control.value)
  for _, w in ipairs({1, 3, 6, 14}) do fits(control, w, 3) end
  control:handle("click", 1, 1)
  eq(control:selected_text(), nil)
  control:set("hello", 2)
  stroke("[1;2H")
  eq(control:selected_text(), "he")
  stroke("[1;2F")
  eq(control:selected_text(), "llo")
  control:set("reset")
  eq(control:selected_text(), nil)
  eq(control:handle("undo"), false)
end

editor:set("A界\r\n\r\ntext", 1)
editor:draw(20, 7, true)
editor:handle("select_down")
eq(editor:selected_text(), "界\r\n")
editor:handle("select_down")
eq(editor:selected_text(), "界\r\n\r\nt")
eq(editor:draw(20, 7, true)[3]:find(ui.style("text_selection"), 1, true) ~= nil, true)
editor:handle("open")
eq(editor.value, "A\r\next")
editor:handle("undo")
eq(editor:selected_text(), "界\r\n\r\nt")
editor:handle("tab")
eq(editor.value, "A\text")
editor:set("abcdef", 1)
editor:draw(4, 5, true)
editor:handle("select_down")
eq(editor:selected_text(), "bcd")
editor:handle("select_document_end")
eq(editor:selected_text(), "bcdef")
editor:handle("select_up")
eq(editor:selected_text(), "b")
editor:handle("select_all")
editor:handle("delete")
eq(editor.value, "")

-- A body always exists. Navigation alone must never add a delimiter to storage.
do
  local title, body, separator = ui.split_document("Title\r\n\r\nBody\n")
  eq(title, "Title")
  eq(body, "\r\nBody\n")
  eq(separator, "\r\n")
end
local doc = ui.document { value = "Trip", placeholder = "Write…" }
local function draw_doc(w, h) return doc:draw(w or 30, h or 8, true) end
eq(plain(draw_doc()[3]):find("Write", 1, true), 2)
doc:handle("open")
eq(doc.active, doc.title)
doc:handle("down")
eq(doc.active, doc.body)
eq(doc.value, "Trip")
doc:handle("backspace")
eq(doc.value, "Trip")
doc:handle("up")
eq(doc.active, doc.title)
doc:handle("click", 7, 9)
eq(doc.active, doc.body)
eq(doc.value, "Trip")
doc:handle("insert", "one two three\nfour")
doc:handle("open")
doc:handle("text", "界")
eq(doc.value, "Trip\none two three\nfour\n界")
local paragraph = draw_doc(11)
eq(plain(paragraph[3]), " one two   ")
eq(plain(paragraph[4]), " three     ")
doc:handle("click", 4, 2)
doc:handle("up")
eq(doc.active, doc.body)
doc:handle("up")
eq(doc.active, doc.title)
doc:handle("select_all")
eq(doc:selected_text(), "Trip")
doc:handle("text", "Ideas")
doc:handle("down")
doc:handle("select_all")
eq(doc:selected_text(), "one two three\nfour\n界")
doc:handle("insert", "abc")
eq(doc.value, "Ideas\nabc")
doc:handle("undo")
doc:handle("undo")
eq(doc.value, "Trip\none two three\nfour\n界")
doc:set("title\tdata\r\n")
doc:handle("text", "line")
doc:handle("open")
eq(doc.value, "title\tdata\r\nline\r\n")
doc:set("Subject\n" .. string.rep("long text ", 15))
doc:handle("document_end")
eq(plain(draw_doc(12, 4)[1]), " Subject    ")
for _, w in ipairs({ 1, 2, 4, 15, 45 }) do
  for _, h in ipairs({ 1, 2, 3, 7 }) do fits(doc, w, h) end
end

local foot = ui.app {
  body = doc, shortcuts = { { "Esc", "Close" } }, counter = true,
  hints = { ui.move_hint, ui.keys_hint, ui.close_hint },
}
for _, notice in ipairs({ false, "Saved", "An error that takes more than one line" }) do
  foot.message = notice
  for _, w in ipairs({ 2, 3, 6, 8, 10, 18, 33, 80 }) do
    for _, h in ipairs({ 2, 6 }) do
      local frame = foot:frame(w, h)
      local first = plain(frame[h - 1] or ""):match("^F1") or plain(frame[h]):match("^F1")
      eq(first, "F1")
      for _, line in pairs(frame) do assert(ui.width(plain(line)) <= w) end
    end
  end
end

-- Mouse capture belongs to the pressed editor through release, including
-- across wrapped rows. No caret should be painted over the left margin.
do
  local note = ui.document { value = "Summer plans\nTravel by train\nTake the ferry" }
  local panel = ui.app { body = note, shortcuts = { { "F1", "Help" } } }
  local function mouse(key, y, x)
    panel:handle(key, y, x)
    return panel:frame(32, 8)
  end
  local lines, row, col = panel:frame(32, 8)
  eq(row, 3)
  eq(col, 2)
  lines, row, col = mouse("click", 1, 2)
  eq(row, 1)
  eq(col, 2)
  eq(lines[1]:find("\27[7m", 1, true), nil)
  lines, row = mouse("drag", 1, 8)
  eq(row, nil)
  eq(note:selected_text(), "Summer")
  mouse("release", 1, 8)
  mouse("drag", 3, 6)
  eq(note:selected_text(), "Summer")
  mouse("click", 4, 6)
  mouse("drag", 4, 3)
  mouse("release", 3, 9)
  eq(note:selected_text(), "by train\nTake")
  panel:handle("text", "X")
  eq(note.value, "Summer plans\nTravel X the ferry")
  panel:handle("undo")
  eq(note:selected_text(), "by train\nTake")
  mouse("click", 3, 2)
  lines, row, col = mouse("release", 3, 2)
  eq(row, 3)
  eq(col, 2)
  eq(note:selected_text(), nil)
  mouse("click", 3, 9)
  mouse("drag", 9, 1)
  mouse("release", 9, 1)
  eq(note:selected_text(), "by train\nTake the ferry")
  panel:handle("help")
  lines, row = panel:frame(32, 8)
  eq(row, nil)

  local wrapped = ui.editor { value = "abc界d\r\nxy" }
  local area = ui.app { body = wrapped }
  area:frame(5, 4)
  area:handle("click", 1, 2)
  area:handle("drag", 2, 3)
  eq(wrapped:selected_text(), "bc界")
  area:handle("release", 3, 2)
  eq(wrapped:selected_text(), "bc界d\r\nx")

  local address = ui.field { prefix = "› ", value = "abcdefghij" }
  local form = ui.app { body = ui.column { address, button } }
  lines, row, col = form:frame(9, 3)
  eq(plain(lines[1]), "› …fghij ")
  eq(col, 9)
  form:handle("click", 1, 4)
  lines, row, col = form:frame(9, 3)
  eq(col, 4)
  form:handle("drag", 1, 6)
  form:frame(9, 3)
  form:handle("release", 2, 7)
  eq(address:selected_text(), "fgh")
  eq(form.focus, address)
  eq(calls, 3)
end

local list = ui.list { items = {
  { id = 1, label = "alpha", icon = "★", detail = "2" },
  { id = 2, label = "beta" },
  "gamma",
  "delta",
  "etc",
} }
list:draw(15, 2, true)
list:handle("page_down")
eq(list:current(), "gamma")
list:draw(15, 2, true)
eq(list.top, 2)
list:handle("wheel_up")
list:draw(15, 2, true)
eq(list.top, 1)
eq(list.index, 3)
list:handle("click", 2, 1)
eq(list:current().id, 2)
list:set_items({ { id = 2, label = "beta v2" }, { id = 1, label = "alpha" } })
eq(list:current().label, "beta v2")
list:filter("xyz")
eq(list:counter(), "0/0")
eq(list:current(), nil)
list:filter("")
eq(list:counter(), "1/2")

do
  local opened
  local cards = ui.list {
    items = {
      { id = 1, label = "First", body = "\r\n  alpha\r\n \t\r\nbeta\nhidden" },
      { id = 2, label = "Second" },
      { id = 3, label = "Third", body = "one two three four" },
      { id = 4, label = "Fourth", body = "last line" },
    },
    preview = function(item) return item.body end,
    open_on_click = true,
    wheel_select = true,
    on_open = function(_, item) opened = item.id end,
  }
  local lines = cards:draw(14, 8, true)
  eq(plain(lines[2]), "    alpha     ")
  eq(lines[2]:find(ui.style("muted") .. "malpha", 1, true) ~= nil, true)
  eq(plain(lines[3]), "    beta…     ")
  eq(plain(lines[4]), "  Second      ")
  eq(plain(lines[6]), "    one two   ")
  eq(plain(lines[7]), "    three four")
  cards:handle("click", 7, 5)
  eq(opened, 3)
  eq(cards:counter(), "3/4")
  lines = cards:draw(14, 4, true)
  eq(plain(lines[2]), "❯ Third       ")
  eq(plain(lines[4]), "    three four")
  cards:handle("page_down")
  eq(cards:current().id, 4)
  lines = cards:draw(30, 4, true)
  eq(plain(lines[2]):match("%S.*%S"), "one two three four")
  cards:handle("wheel_up")
  eq(cards:current().id, 1)
  fits(cards, 5, 4)
  eq(#cards:draw(20, 1, true), 1)
  cards:handle("last")
  eq(plain(cards:draw(16, 2, true)[2]), "    last line   ")
end

local multi = ui.list { multiple = true, items = { "One", "Two", "Three" } }
multi:draw(20, 3, true)
multi:handle("text", " ")
multi:handle("click", 3, 4)
eq(table.concat(multi:selected_items()), "OneThree")
multi:filter("One")
eq(#multi:selected_items(), 2)
multi:set_items({ "One", "Two" })
eq(#multi:selected_items(), 1)
multi:toggle()
eq(#multi:selected_items(), 0)
field:set("ab界c")
field:draw(20, 1, true)
field:handle("click", 1, 5)
eq(field.cursor, 2)

local data = { { name = "β", n = 11 }, { name = "a", n = 2 }, { name = "c", n = 2 } }
local grid =
  ui.table { items = data, columns = { { key = "name", title = "Name" }, { key = "n", width = 5, align = "right" } } }
grid:draw(20, 4, true)
grid:handle("click", 1, 20)
eq(grid.sorted, 2)
eq(grid.rows[1].item.name, "a")
eq(grid.rows[2].item.name, "c")
eq(data[1].name, "β")
eq(grid:current(), data[1])
grid:sort(2)
eq(grid.index, 1)
grid:filter("11")
eq(grid:counter(), "1/1")
grid:handle("text", "s")
eq(grid.sorted, 1)
grid:handle("text", "S")
eq(grid.desc, true)

local opened, reads = nil, 0
local files = assert(ui.file_view {
  path = "/test",
  list_dir = function(path)
    reads = reads + 1
    if path == "/test" then
      return { status = "ok", path = path, entries = {
        { name = "z.lua", file = true },
        { name = "dir" },
        { name = ".hidden", file = true },
      } }
    elseif path == "/test/dir" then
      return { status = "ok", path = path, entries = { { name = "foo bar.md", file = true, symlink = true } } }
    end
    return nil, "missing"
  end,
  on_open = function(_, entry) opened = entry.path end,
})
eq(files:current().name, "dir")
files:handle("right")
eq(files:counter(), "1/4")
files:handle("right")
eq(files:current().name, "foo bar.md")
files:handle("open")
eq(opened, "/test/dir/foo bar.md")
files:handle("left")
eq(files:current().name, "dir")
files:handle("text", "fb")
eq(files:counter(), "1/1")
assert(files:draw(32, 5, true)[2]:find(ui.theme.match, 1, true))
files:refresh()
eq(files:current().path, opened)
eq(reads, 4)
files:handle("clear")
eq(files:load("/bad"), false)
eq(files:directory(), "/test")
eq(ui.file_style { name = "script.LUA", file = true }.color, 34)
ui.file_type("★", "danger", "abc")
eq(ui.file_style { name = "x.abc", file = true }.icon, "★")

local status = ui.status { left = { { "Active", "success" } }, right = "3/4" }
eq(plain(status:draw(12)[1]), "Active   3/4")
local viewer = ui.text_view { text = "short\nlong long long\nend" }
viewer:draw(10, 2)
viewer:handle("last")
eq(viewer.top, 3)
local progress = ui.progress { value = 0.675 }
for _, w in ipairs({ 1, 2, 3, 4, 5, 6, 7, 8, 9, 12, 20, 33, 60, 120 }) do
  for _, node in ipairs({ status, field, viewer, check, select, button, files, grid, list, progress, ui.rule() }) do
    fits(node, w, 4)
  end
  for h = 1, 8 do
    local frame = box:frame(w, h)
    for y, line in pairs(frame) do
      assert(y <= h and y >= 1)
      assert(ui.width(plain(line)) <= w, plain(line))
    end
  end
end
if rex then
  for _, viewer_path in ipairs({
    "plugins/files/browser.lua",
    "plugins/processes/viewer.lua",
    "plugins/ports/viewer.lua",
    "lib/ui/demo.lua",
  }) do
    local cmd = ui.command(root .. "/" .. viewer_path, {}, true)
    eq(#cmd, 6)
    assert(#cmd[4] < 131072)
    assert(loadstring(cmd[4]))
  end
end
print("Passed " .. checks .. " UI checks")
