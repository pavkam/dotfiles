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
do
  for i, name in ipairs({ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" }) do
    local bright = "bright_" .. name
    eq(ui.palette[name], i - 1)
    eq(ui.palette[bright], i + 7)
    eq(ui.style(name), tostring(29 + i))
    eq(ui.style(bright), tostring(89 + i))
    eq(ui.style { bg = name }, tostring(39 + i))
    eq(ui.style { bg = bright }, tostring(99 + i))
  end
  eq(ui.style("accent"), ui.style("cyan"))
  eq(ui.style("text_selection"), ui.style { fg = "black", bg = "bright_cyan" })
  for _, role in ipairs({ "muted", "divider" }) do
    eq(ui.line(1, { { "│", role } }, { background = "selection" }), ui.paint("37;100", "│"))
    eq(ui.line(1, { { "│", role } }), ui.paint(ui.style(role), "│"))
  end
  eq(pcall(ui.style, { fg = "unknown" }), false)
  ui.set_theme { accent = "magenta", selection = { bg = "blue" } }
  eq(ui.style("accent"), ui.style("magenta"))
  eq(ui.selection.background, "44")
  ui.set_theme()
  eq(ui.style("accent"), ui.style("cyan"))
end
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

do
  local copied
  local rich = ui.rich_text{
    paragraphs = { { { "a界", "accent" }, " ", { "red", "danger" } }, "one\ttwo", "" },
    on_copy = function(_, text) copied = text return true end,
  }
  local app = ui.app{ body = rich, focus = rich }
  local frame, row = app:frame(16, 6)
  eq(row, nil)
  eq(plain(frame[1]), "a界 red" .. string.rep(" ", 9))
  eq(frame[1]:find(ui.paint(ui.style("danger"), "red"), 1, true) ~= nil, true)
  app:handle("click", 1, 2)
  app:handle("drag", 2, 8)
  app:handle("release", 2, 8)
  eq(rich:selected_text(), "界 red\none\t")
  frame = app:frame(16, 6)
  eq(frame[1]:find(ui.paint(ui.style("text_selection"), "界 red"), 1, true) ~= nil, true)
  app:handle(app:binding("\3"))
  eq(copied, "界 red\none\t")
  app:frame(4, 4)
  eq(rich:selected_text(), copied)
  for _, operation in ipairs({ "text", "insert", "cut", "undo", "delete", "backspace", "open", "tab" }) do
    eq(rich:handle(operation, "replace"), false)
  end
  eq(rich:selected_text(), copied)
  rich:handle("document_start")
  rich:handle("right")
  rich:handle("select_right")
  eq(rich:selected_text(), "界")
  rich:handle("select_document_end")
  eq(rich:selected_text(), "界 red\none\ttwo\n")
  rich:handle("select_all")
  eq(rich:selected_text(), "a界 red\none\ttwo\n")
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

-- Refresh shares the footer rule. No layout, caret, or data work per animation step.
do
  local calls, layouts, reason = 0, 0
  local field = ui.field{ value = "Keep editing" }
  local panel = ui.app{
    body = field, hints = { ui.keys_hint, ui.close_hint }, counter = "3/7",
    shortcuts = { { "Ctrl+R", "Refresh" } },
    before_frame = function() layouts = layouts + 1 end,
    on_refresh = function(self, why)
      eq(self.refreshing, true)
      calls, reason = calls + 1, why
    end,
  }
  local still, row, col = panel:frame(42, 8)
  local divider = panel.divider_row
  eq(divider, 7)
  eq(panel:handle("refresh"), true)
  eq(reason, "manual")
  local start = panel.pulse_start
  local frame, r, c = panel:frame(42, 8)
  eq(r, row)
  eq(c, col)
  panel:animate(frame, start)
  eq(plain(frame[divider]):sub(1, 4), " ━")
  eq(panel:animate(frame, start + 0.3), true)
  eq(plain(frame[divider]):find("━", 1, true) > 2, true)
  for i = 1, 8 do
    if i ~= divider then eq(frame[i], still[i]) end
  end
  eq(panel:animate(frame, start + 1), true)
  eq(frame[divider], still[divider])
  eq(panel.pulse_start, nil)
  eq(layouts, 2)
  eq(calls, 1)
  panel:refresh("auto")
  eq(reason, "auto")
  panel.refreshing = true
  panel:animate(frame, panel.pulse_start + 1.5)
  eq(plain(frame[divider]):find("━", 1, true) ~= nil, true)
  panel.refreshing = nil
  panel:frame(8, 2)
  eq(panel.divider_row, nil)
  panel:handle("help")
  panel:handle("refresh")
  eq(calls, 2)
  panel:handle("quit")
  panel:push(ui.app{ body = ui.label{ text = "Other page" } })
  panel:handle("refresh")
  eq(calls, 2)
  panel:pop()
  panel.on_refresh = function() error("refresh failed") end
  eq(pcall(panel.refresh, panel), false)
  eq(panel.refreshing, nil)
  for _, width in ipairs({ 1, 2, 3, 8, 14, 20, 100 }) do
    for _, phase in ipairs({ 0, 0.15, 0.5, 0.95, 1 }) do
      eq(ui.width(plain(ui.divider(width, phase))), width)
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

-- An item can be redrawn between presses. Only a matching pair activates it.
do
  local opens, dispatched = 0, 0
  local function opened() opens = opens + 1 end
  local items = { { id = "a", label = "One" }, { id = "b", label = "Two" } }
  local left = ui.list{ items = items, on_open = opened, preview = function() return "More" end }
  local right = ui.table{ items = items, columns = { { key = "label" } }, on_open = opened }
  local panel = ui.app{
    body = ui.row{ left, right },
    on_key = function(_, key)
      if key == "open" then dispatched = dispatched + 1 end
    end,
  }
  local function press(y, x)
    panel:frame(60, 8)
    panel:handle("click", y, x)
    panel:handle("release", y, x)
  end
  press(1, 5)
  panel:handle("idle")
  left:set_items{ { id = "a", label = "Updated" }, items[2] }
  press(2, 5)
  eq(opens, 1, "preview and title share an ID")
  eq(dispatched, 1)
  press(1, 5)
  eq(opens, 1, "third press starts a new pair")
  press(2, 36)
  eq(opens, 1, "same ID in another widget")
  press(2, 36)
  eq(opens, 2)
  eq(dispatched, 2)
  press(1, 36)
  press(1, 36)
  eq(right.sorted, 1)
  eq(opens, 2, "header sorts without opening")
  press(1, 4)
  press(3, 4)
  eq(left:current().id, "b")
  press(8, 3)
  press(3, 4)
  panel:handle("drag", 3, 5)
  press(3, 4)
  panel:handle("up")
  press(3, 4)
  panel.last_click.time = panel.last_click.time - 1
  press(3, 4)
  left:set_items{ items[1], { id = "c", label = "Changed" } }
  press(3, 4)
  eq(opens, 2, "different, interrupted, late and replaced rows only select")
  press(3, 4)
  eq(opens, 3)
  local standalone = ui.list{ items = items, multiple = true, on_open = opened }
  standalone:draw(30, 5)
  standalone:handle("click", 1, 4)
  standalone:handle("click", 1, 4)
  eq(opens, 3, "marking a checkbox never opens the row")
  standalone:handle("click", 1, 8)
  standalone:handle("click", 1, 8)
  eq(opens, 4)
  panel.keys = { ["\r"] = "inspect" }
  function panel:on_key(action)
    if action == "inspect" then dispatched = dispatched + 1 return true end
  end
  press(1, 5)
  press(1, 5)
  eq(dispatched, 4, "custom Enter binding")
  eq(opens, 4, "an app action consumes the double-click once")
  standalone.open_on_click = true
  standalone:handle("click", 1, 8)
  eq(opens, 5)
  standalone:handle("click", 1, 8)
  eq(opens, 5, "single-click widgets open only once per double-click")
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

do
  local records = ui.records{
    items = { "one", "two" }, whole_records = true,
    render = function(item, width, selected, height)
      local rows = { { item } }
      if height >= 2 then rows[2] = { "detail" } end
      return rows
    end,
  }
  eq(#records:draw(24, 3, true), 2)
  eq(records.preview_hits[3], nil)
  records:handle("down")
  eq(#records:draw(24, 1, true), 1)
  eq(records.preview_hits[1], 2)
  local chart = ui.sparkbars({ 0, 25, 50, 75, 100, 125 }, 6, 3, 100)
  eq(chart[1], "   ▂██")
  eq(chart[2], "  ▄███")
  eq(chart[3], "·▆████")
  eq(ui.sparkbars({ 25 }, 3, 2, 100)[2], "  ▄")
end
eq(ui.sparkline({}, 3), "   ")
eq(ui.sparkline({ 0, 25, 100, 150 }, 4, 100), "·▂██")
eq(ui.sparkline({ 200, 0, 1, 2 }, 3), "·▄█")
eq(ui.sparkline({ 0, 0 }, 3), " ··")
eq(ui.sparkline({ 8 }, 0), "")
do
  local table_view = ui.table{
    items = { { name = "shell" } },
    columns = { { key = "name", format = function(value, item, width, selected)
      return { { "▾ ", "accent" }, { value, selected and "selected" or "text" } }
    end } },
  }
  local line = table_view:draw(24, 3, true)[2]
  eq(plain(line):sub(1, #"❯ ▾ shell"), "❯ ▾ shell")
  eq(line:find("\27[36;100m", 1, true) ~= nil, true)
  fits(table_view, 4, 2)
end

do
  local function column(align)
    return ui.table {
      items = { { id = "42" } },
      columns = { { title = "ID", key = "id", width = 8, align = align,
        format = function() return { { "4", "accent" }, { "2", "success" } } end } },
    }
  end
  for _, mode in ipairs({ { nil, 0 }, { "left", 0 }, { "center", 3 }, { "right", 6 } }) do
    local view, pad = column(mode[1]), mode[2]
    local lines = view:draw(12, 3, true)
    local function aligned(text) return string.rep(" ", pad) .. text .. string.rep(" ", 8 - pad) end
    eq(plain(lines[1]), "  " .. aligned("ID"))
    eq(plain(lines[2]), "❯ " .. aligned("42"))
    local field = ui.field { value = "42" }
    view:edit_cell(1, field)
    local edited, y, x = view:draw(12, 3, true)
    eq(plain(edited[2]), plain(lines[2]))
    eq(y, 2)
    eq(x, 5 + pad)
    view:handle("click", y, 3 + pad)
    view:handle("drag", y, x)
    eq(field:selected_text(), "42")
  end
  eq(pcall(column, "middle"), false)
end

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

do
  local empty = ui.table {
    columns = { { key = "name", title = "Name" } },
    empty = { text = "Nothing here", short = "Empty", art = { ".---.", "---|   |---", "'---'" } },
  }
  for _, h in ipairs({ 15, 16 }) do
    local rows = empty:draw(22, h)
    eq(plain(rows[7]), "     Nothing here     ")
    eq(plain(rows[11]), "        '---'         ")
    eq(plain(empty:draw(9, h)[9]), "  Empty  ")
  end
  local short = empty:draw(22, 5)
  eq(plain(short[4]), "     Nothing here     ")
  eq(#short, 4)
  empty:filter("missing")
  eq(plain(empty:draw(22, 15)[2]):sub(1, 10), "No matches")
end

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
eq(ui.file_style { name = "script.LUA", file = true }.color, "blue")
eq(ui.file_style { name = "src" }.color, "accent")
ui.file_type("★", "danger", "abc")
eq(ui.file_style { name = "x.abc", file = true }.icon, "★")

do
  local pane = ui.app{ body = files }
  pane:frame(60, 12)
  local index = files:counter()
  pane:handle("click", 1, 3)
  pane:handle("click", 1, 3)
  eq(files:counter(), index, "file path header is not an entry")
  opened = nil
  pane:handle("click", 3, 8)
  pane:handle("release", 3, 8)
  eq(opened, nil)
  pane:handle("click", 3, 8)
  eq(opened, "/test/dir/foo bar.md")
  pane:handle("click", 2, 8)
  pane:handle("click", 2, 8)
  eq(files:counter(), "1/3", "double-click folds the directory")
end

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
do
  local selected, opened
  local tabs = ui.tabs{
    items = { { label = "Alpha", icon = "A" }, { label = "Beta", icon = "B" }, { label = "界面" } },
    on_change = function(_, item) selected = item.label end,
  }
  eq(tabs.height, 2)
  local strip = tabs:draw(39, 2)
  eq(#strip, 2)
  eq(plain(strip[1]), "   A  Alpha    B  Beta    界面  " .. string.rep(" ", 7))
  eq(plain(strip[2]), string.rep("─", 39))
  eq(tabs.hits[1][1], 2)
  eq(tabs.hits[1][2], 13)
  eq(tabs.hits[2][1], 14)
  eq(tabs.hits[3][2], 32)
  eq(strip[1]:sub(1, 1), " ")
  eq(strip[1]:find("\27[106m  ", 1, true), 2)
  eq(strip[1]:find("\27[30;106mA  Alpha", 1, true) ~= nil, true)
  eq(strip[1]:find("━", 1, true), nil)
  tabs:handle("click", 1, 38)
  tabs:handle("click", 2, 18)
  eq(selected, nil)
  tabs:handle("click", 1, 31)
  eq(selected, "界面")
  tabs:handle("click", 1, 1)
  eq(tabs:current().label, "界面")
  tabs:handle("tab")
  eq(selected, "Alpha")
  tabs:handle("backtab")
  eq(selected, "界面")
  ui.set_theme { tab_text = { fg = 16 }, tab_background = { bg = 117 } }
  eq(tabs:draw(39, 1)[1]:find("\27[38;5;16;48;5;117m界面", 1, true) ~= nil, true)
  ui.set_theme()
  local pages = ui.tabs { items = { "One", "Two" } }
  for w = 1, 65 do fits(pages, w, 1) end
  pages:handle("click", 1, pages.hits[2][1])
  eq(pages:current(), "Two")
  tabs.icons = false
  for _, w in ipairs({ 1, 5, 8, 12, 16, 46 }) do fits(tabs, w, 2) end

  local tree = ui.tree{
    roots = {
      { id = "group", label = "Group", children = {
        { id = "a", label = "A" }, { id = "b", label = "B" },
      } },
      { id = "c", label = "C" },
    },
    render = function(item) return { { item.label }, { { "details", "muted" } } } end,
    on_open = function(_, item) opened = item.id end,
  }
  fits(tree, 30, 8)
  tree:handle("click", 3, 1)
  eq(tree:current().id, "a")
  tree:handle("click", 2, 2)
  eq(opened, "a")
  tree:handle("left")
  eq(tree:current().id, "group")
  tree:handle("left")
  eq(#tree.rows, 2)
  tree:filter("B")
  eq(tree:current().id, "b")
  tree:filter("")
  eq(#tree.rows, 2)
  tree:handle("right")
  tree:handle("right")
  eq(tree:current().id, "a")
  tree:handle("last")
  fits(tree, 8, 3)
  eq(tree.preview_hits[2], 4)
  fits(tree, 1, 1)
  tree:filter("nonexistent")
  fits(tree, 20, 2)
  eq(tree:current(), nil)
end

do
  local results = ui.list { items = { "Alpha", "Beta", "Gamma" } }
  local panel = ui.app {
    body = results, search = results, keys = { q = "quit", j = "down" },
    shortcuts = { { "Enter", "Open" } }, hints = { ui.keys_hint, ui.move_hint, ui.close_hint },
  }
  local frame = panel:frame(80, 14)
  assert(plain(frame[14]):find("F1 Keys  Type to filter", 1, true))
  eq(panel:binding("q"), nil)
  eq(panel:binding("j"), nil)
  for _, raw in ipairs({ "\17", "[113;5u", "\3", "[99;5u" }) do eq(panel:binding(raw), nil) end
  panel:handle("text", "alpha")
  local lines, row, col = panel:frame(80, 14)
  eq(row, 1)
  eq(col, 65)
  eq(plain(lines[1]):find("", 1, true), 57)
  assert(plain(lines[2]):find("Alpha", 1, true))
  eq(panel.boxes[1].y, 2)
  eq(results:counter(), "1/1")
  panel:handle("click", row, col - 5)
  panel:handle("drag", row, col)
  panel:handle("release", row, col)
  eq(panel:search_box():selected_text(), "alpha")
  panel:handle("insert", "bet")
  eq(results:current(), "Beta")
  panel:handle("undo")
  eq(results.query, "alpha")
  panel:handle("select_all")
  panel:handle("backspace")
  eq(results.query, "")
  panel:handle("insert", "αβ/界")
  for _, w in ipairs({ 1, 3, 9, 10, 16, 28, 64 }) do
    for h = 1, 10 do
      local rows, y, x = panel:frame(w, h)
      for i, line in pairs(rows) do assert(i <= h and ui.width(plain(line)) <= w) end
      assert(not y or (x > 0 and x <= w and y <= h))
    end
  end
  panel:handle("quit")
  eq(results.query, "")
  eq(panel.closed, nil)
  panel:handle("quit")
  eq(panel.closed, true)
end

if rex then
  for _, viewer_path in ipairs({
    "plugins/files/browser.lua",
    "plugins/browser/viewer.lua",
    "plugins/notes/viewer.lua",
    "plugins/tasks/viewer.lua",
    "plugins/processes/viewer.lua",
    "plugins/ports/viewer.lua",
    "lib/ui/demo.lua",
  }) do
    local cmd = ui.command(root .. "/" .. viewer_path, { name = "sample", work_block = "work" }, true)
    eq(#cmd, 6)
    for _, arg in ipairs(cmd) do assert(#arg < 131072, viewer_path) end
    local payload = assert(rex.json.decode(cmd[6]))
    assert(loadstring(payload.viewer, "@" .. viewer_path))
    -- Run both bundle entry points without opening an interactive viewer.
    local probe = [[local ui = ...
return ui.style("accent"), rex.args.name, ui.relaunch{ name = "child" }]]
    payload.viewer = probe
    local host = { json = rex.json, args = payload }
    local env = setmetatable({ rex = host }, { __index = _G })
    env.loadstring = function(source, chunk)
      return setfenv(assert(loadstring(source, chunk)), env)
    end
    local accent, name, child = env.loadstring(cmd[4])()
    eq(accent, ui.style("cyan"))
    eq(name, "sample")
    eq(child[4], cmd[4])
    eq(child[5], cmd[5])
    local child_payload = assert(rex.json.decode(child[6]))
    eq(child_payload.viewer, probe)
    eq(child_payload.options.name, "child")
    eq(child_payload.options.work_block, "work")
    eq(child_payload.options.source_block, nil)
  end
end
-- Drive the same key handlers as a viewer, using a clipboard and live pane
-- inventory owned by the fixture. A paste event must never submit the text.
do
  local blocks, copied, sent, focused, mode = {}, nil, {}, nil, false
  local host = { args = { work_block = "work" }, block_id = "viewer", session_id = "session" }
  local function pane(id, name, window, app, label)
    local b = { block_id = id, label = label or id, placement = "placed", window_id = window or "tab",
      creator_name = "com.superlogical.terminal", name = name, app = app }
    blocks[#blocks + 1] = b
    return b
  end
  pane("viewer", "rex", nil, "rex-files")
  local opener = pane("work", "zsh")
  local agent = pane("assistant", "node", nil, "codex")
  pane("other-tab", "zsh", "elsewhere")
  pane("file-list", "rex", nil, "rex-files")
  pane("build", "bash", nil, nil, "task-build")
  local shell = pane("terminal", "fish")
  host.session = {
    list_blocks = function() return { blocks = blocks } end,
    focus_block = function(args) focused = args.block_id return {} end,
  }
  function host.exec(_, opts) copied = opts.stdin return { ok = true } end
  host.block = { call = function(_, method, args)
    for _, b in ipairs(blocks) do
      if b.block_id == args.block_id then
        if method == "modes" then return { modes = { { number = 2004, set = mode } } } end
        if method == "program_status" then return { records = b.app and { { app = b.app } } or {} } end
        if method == "process" then return { foreground = { name = b.name } } end
      end
    end
    error(method)
  end }
  function host.call(method, args)
    eq(method, "block.event")
    eq(args.session_id, "session")
    eq(args.event.type, "paste")
    sent[#sent + 1] = { id = args.block_id, text = args.event.payload.text }
    return {}
  end
  local value = "/src/with spaces"
  local field = ui.field{ value = "filter" }
  local view = ui.app{ body = field, focus = field, host = host, selection_value = function() return value end }
  local function press(raw) view:handle(view:binding(raw)) end
  press("\3")
  eq(copied, value)
  eq(#sent, 0)
  eq(view.closed, nil)
  press("[118;5u")
  eq(sent[1].id, "work")
  eq(sent[1].text, value)
  eq(focused, "work")
  view:handle("select_all")
  press("\22")
  eq(copied, "filter")
  eq(sent[2].text, "filter")
  view:handle("right")
  opener.window_id = "elsewhere"
  press("\22")
  eq(focused, agent.block_id)
  agent.app, agent.name = nil, "bash"
  press("\22")
  eq(#view.pages, 1)
  eq(#sent, 3)
  view:handle("text", "fish")
  eq(view.pages[1].focus:current().id, "terminal")
  eq(view.pages[1].focus:counter(), "1/1")
  view:handle("quit") -- Clear the chooser filter before dismissing it.
  eq(#view.pages, 1)
  view:handle("quit")
  eq(#sent, 3)
  press("\22")
  view:handle("down")
  shell.window_id = "elsewhere"
  view:handle("open")
  eq(#view.pages, 0)
  eq(#sent, 3)
  eq(view.edit_notice, "Work pane no longer available")
  shell.window_id = "tab"
  press("\22")
  view:handle("down")
  view:handle("open")
  eq(focused, shell.block_id)
  eq(#sent, 4)
  shell.placement = "detached"
  value = "line one\nline two"
  press("\22")
  eq(copied, value)
  eq(#sent, 4)
  mode = true
  press("\22")
  eq(sent[5].text, value)
  value = "line\27[2J"
  press("\22")
  eq(#sent, 5)
  agent.window_id = "elsewhere"
  value = "copy only"
  press("\22")
  eq(view.edit_notice, "Copied · No work pane in this tab")
  eq(copied, value)
  value = nil
  press("\3")
  eq(view.edit_notice, "Nothing selected")
  eq(copied, "copy only")
end

print("Passed " .. checks .. " UI checks")
