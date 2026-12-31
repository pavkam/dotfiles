-- Run under Rex, Lua 5.1+ or LuaJIT, without changing a terminal or any files.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
-- A desktop clipboard tool, so copies go through the fake host's exec.
ui.clipboard_writer = function() return { "pbcopy" } end
local checks = 0
local function eq(actual, expected, context)
  checks = checks + 1
  assert(
    actual == expected,
    (context or "check") .. " expected " .. tostring(expected) .. ", got " .. tostring(actual)
  )
end
local function plain(line) return (line:gsub("\27%[[%d;]*m", "")) end
-- Draw nodes that return no rows of their own.
local function row_text(node, w) return ui.compose(node, w, 1)[1] end
local function footer_lines(w, options)
  local rows = {}
  for i, row in ipairs(ui.footer(w, options)) do rows[i] = row_text(row, row.cells) end
  return rows
end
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
  -- A change glow only changes at its colour steps, so the loop wakes per step, not per frame.
  local list = ui.list{ items = { { id = "a", label = "alpha" } }, id_of = function(i) return i.id end,
    format = function(i) return { label = i.label } end, highlight_changes = function(i) return i.label end }
  local page = ui.app{ body = list, focus = list, hints = { ui.actions_hint } }
  local frame = page:frame(40, 6)
  list:set_items({ { id = "a", label = "alpha changed" } })
  frame = page:frame(40, 6)
  local start = os.clock()
  page:animate(frame, start)
  assert(page.motion_active, "a glowing row is motion")
  eq(page.motion_full, false, "the glow alone never asks for full frame rate")
  assert(type(page.motion_next) == "number" and page.motion_next > start, "the next glow step is scheduled")
  assert(page.motion_next - start <= ui.motion.glow / 2 + 0.01, "steps come well within the glow duration")
end
do
  -- Errors read as plain words, decode CR/LF and keep every footer row.
  eq(ui.readable_error("Check the board.%0D%0Aalex@127.0.0.1: Permission denied (publickey)."),
    "Can't reach 127.0.0.1: authentication failed (key rejected)")
  eq(ui.readable_error("Connection timed out during banner exchange%0D%0AConnection to rigbox port 2299 timed out", "rigbox"),
    "Can't reach rigbox: timed out")
  for _, reason in ipairs({ "Permission denied", "Permission denied (os error 13)" }) do
    eq(ui.readable_error("Setting not saved: " .. reason), "Setting not saved: " .. reason)
  end
  eq(ui.readable_error("me@box: Permission denied (publickey,keyboard-interactive)."),
    "Can't reach box: authentication failed (key rejected)")
  eq(ui.readable_error("Cannot update Notes: [Errno 13] Permission denied: '/path'"),
    "Access denied. Check file and folder permissions.")
  eq(ui.readable_error("line one\r\nline two"), "line one line two")
  local list = ui.list{ items = { "a" } }
  local page = ui.app{ body = list, focus = list, hints = { ui.actions_hint, ui.refresh_hint }, on_refresh = function() end,
    message = function() return "alex@127.0.0.1: Permission denied (publickey)." end }
  local frame = page:frame(60, 10)
  local text = {}
  for i, line in ipairs(frame) do text[i] = plain(line) end
  assert(text[9]:find("Can't reach 127.0.0.1: authentication", 1, true), "the error rides on the divider: " .. text[9])
  assert(text[9]:find("⌃R Retry", 1, true), "it offers the retry key")
  assert(text[10]:find("⌃P Actions", 1, true) and text[10]:find("⌃R Refresh", 1, true), "the footer keeps its keys")
end
do
  -- Grouped lists put each group in its own column from group_columns cells.
  local grouped = ui.grouped_list{
    items = { { id = "a", g = "one" }, { id = "b", g = "two" }, { id = "c", g = "two" } },
    groups = { { id = "one", title = "One" }, { id = "two", title = "Two" }, { id = "three", title = "Three", empty = "None" } },
    group_of = function(item) return item.g end, id_of = function(item) return item.id end,
    format = function(item) return { label = "item " .. item.id } end, group_columns = 60,
  }
  local wide = grouped:draw(90, 6, true)
  local first = plain(wide[1])
  assert(first:find("One", 1, true) and first:find("Two", 1, true) and first:find("Three", 1, true), first)
  for _, line in ipairs(wide) do eq(ui.width(plain(line)), 90) end
  local col = plain(wide[3])
  local x = col:find("item b", 1, true)
  assert(x, col)
  grouped:handle("click", 3, x)
  eq(grouped:current().id, "b", "a click picks the row in the clicked column")
  local narrow = grouped:draw(50, 12, true)
  assert(not plain(narrow[1]):find("Two", 1, true), "narrow panes stack groups")
end
do
  local count = 0
  local list = ui.grouped_list{
    groups = { { id = "a", title = "Alpha", detail = "Ignored", detail_style = "success", empty = "No A" },
      { id = "b", title = "Beta", empty = "No B" } },
    group_of = function(item) return item:sub(1, 1) end, continuous = true, scrollbar = true, group_gap = true,
    preview = function(item) count = count + 1 return item .. " preview" end,
  }
  local empty = list:draw(36, 8, true)
  assert(plain(empty[1]):find("Alpha ─") and plain(empty[1]):find("Ignored"))
  assert(plain(empty[3]):find("No A") and plain(empty[7]):find("No B"))
  eq(list:counter(), "0/0")
  list:set_items{ "a1", "a2", "b1" }
  local lines = list:draw(32, 12, true)
  eq(list:row_at(1, 4), nil)
  eq(list:row_at(2, 4), nil, "Space below a title has no hit target")
  eq(list:row_at(6, 4), 2)
  eq(list:row_at(8, 4), nil)
  eq(list:row_at(9, 4), nil)
  eq(list:row_at(11, 4), 3)
  list:handle("click", 11, 4)
  eq(list:current(), "b1")
  lines = list:draw(24, 5, true)
  assert(plain(lines[5]):find("b1 preview") and list.bar)
  local cached = count
  list:draw(24, 5, true)
  eq(count, cached, "Reuse wrapped previews between frames")
  list.preview = nil
  lines = list:draw(36, 10, true)
  eq(list:row_at(8, 4), 3)
  eq(list:current(), "b1")
end
do
  -- Selected rows keep coloured text legible: WCAG contrast against the truecolor selection
  -- fill with the Tomorrow Night palette Rex ships (bg #1d1f21). Text roles ≥4.5:1, status ≥3:1.
  local function lum(hex)
    local c = {}
    for i, at in ipairs({ 2, 4, 6 }) do
      local v = tonumber(hex:sub(at, at + 1), 16) / 255
      c[i] = v <= 0.03928 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
    end
    return 0.2126 * c[1] + 0.7152 * c[2] + 0.0722 * c[3]
  end
  local function contrast(a, b)
    local x, y = lum(a), lum(b)
    return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05)
  end
  local saved = ui.color_depth()
  ui.set_color_depth(24)
  local fill = "#" .. ui.theme.selection:match("^48;2;(%d+);(%d+);(%d+)$") and string.format("#%02x%02x%02x",
    ui.theme.selection:match("^48;2;(%d+);(%d+);(%d+)$")) or nil
  assert(fill, "the truecolor selection is an RGB fill: " .. ui.theme.selection)
  local inks = { text = "#c5c8c6", selected = "#ffffff", accent = "#8abeb7", success = "#b5bd68",
    warning = "#f0c674", info = "#81a2be", special = "#b294bb", selected_muted = "#c5c8c6" }
  for role, ink in pairs(inks) do
    assert(contrast(ink, fill) >= 4.5, role .. " on the selection " .. contrast(ink, fill))
  end
  assert(contrast("#cc6666", fill) >= 3, "danger on the selection")
  assert(ui.theme.selection ~= ui.theme.selection_inactive, "an unfocused view uses a dimmer band")
  ui.set_color_depth(saved)
  local muted = ui.line(10, { { "path", "muted" } }, { background = "selection_inactive" })
  assert(muted:find(ui.theme.selected_muted, 1, true), "muted text is promoted on any selection band")
  local list = ui.list{ items = { "a" } }
  assert(list:draw(10, 1, false)[1]:find(ui.theme.selection_inactive, 1, true), "an unfocused list dims its selection")
  assert(list:draw(10, 1, true)[1]:find(ui.theme.selection, 1, true))
end
do
  -- Command palette: F10 lists the page's commands with their keys; type to filter, Enter runs.
  local list = ui.list{ items = { "alpha", "beta" } }
  local ran = {}
  local page = ui.app{
    body = list, focus = list, search = list, keys = { F4 = "edit", F8 = "remove", ["\2"] = "bold" },
    hints = { ui.actions_hint, ui.refresh_hint, { "F4", "Edit" }, { "F8", "Delete", "danger" }, { "⌃B", "Bold" } },
    shortcuts = { { section = "Files" }, { "Ctrl+N", "New folder", action = "mkdir" } },
    actions = { { label = "&Archive", key = "Alt+A", section = "Files", run = function() ran[#ran + 1] = "archive" end },
      { label = "Share", section = "Files", action = "share", enabled = function() return false end, reason = "Needs a remote" } },
    on_key = function(_, key) if key ~= "idle" then ran[#ran + 1] = key end end,
  }
  page:frame(90, 28)
  eq(page:binding("[21~"), "palette", "F10 opens the palette when the plugin leaves it free")
  assert(page:handle("palette"))
  eq(#page.pages, 1)
  local text = plain(table.concat(page:frame(90, 60), "\n"))
  for _, want in ipairs({ "Archive", "Delete", "Edit", "Bold", "⌃B", "New folder", "⌃N", "Refresh", "Needs a remote" }) do
    assert(text:find(want, 1, true), want .. "\n" .. text)
  end
  local inside = {}
  for line in text:gmatch("[^\n]+") do inside[#inside + 1] = line:match("│(.*)│") end
  assert(not table.concat(inside, "\n"):find("Help", 1, true), "Help is not a palette command")
  for _, size in ipairs({ { 46, 40 }, { 90, 28 }, { 160, 14 }, { 30, 8 } }) do
    for _, line in ipairs(page:frame(size[1], size[2])) do eq(ui.width(plain(line)), size[1]) end
  end
  for ch in ("del"):gmatch(".") do page:handle("text", ch) end
  page:frame(90, 28)
  eq(page.pages[1].focus:current().label, "Delete", "typing filters by label")
  page:handle("open")
  eq(#page.pages, 0)
  eq(ran[#ran], "remove", "Enter runs the command's action")
  page:handle("palette")
  local first = plain(table.concat(page:frame(90, 28), "\n"))
  assert(first:find("Recent", 1, true) and first:find("Recent[^\n]*\n[^\n]*\n?[^\n]*Delete"), "recent commands lead\n" .. first)
  for ch in ("share"):gmatch(".") do page:handle("text", ch) end
  page:frame(90, 28)
  page:handle("open")
  eq(#page.pages, 1, "a disabled command stays in the palette")
  page:handle("quit")
  page:handle("quit")
  eq(#page.pages, 0, "Esc clears the query, then closes")
  local bound = ui.app{ body = list, focus = list, keys = { ["\16"] = "pin" }, hints = { ui.actions_hint } }
  eq(bound:binding("\16"), "pin", "a plugin's own Ctrl+P wins")
  eq(bound:binding("[21~"), "palette")
end
do
  local list = ui.list{ scrollbar = true, items = {
    { label = "One", detail = "F1" }, { label = "Two", detail = "F2" }, { label = "Three", detail = "F3" },
  } }
  local lines = list:draw(20, 2, true)
  eq(plain(lines[1]), "❯ One           F1 █")
  eq(plain(lines[2]), "  Two           F2 │")
  eq(list:row_at(2, 18), 2)
  eq(list:row_at(2, 19), nil, "The blank cell is not selectable")
  eq(list:row_at(2, 20), nil)
  lines = list:draw(20, 3, true)
  eq(plain(lines[1]), "❯ One             F1", "Fitting the list restores both cells")
  eq(list:row_at(2, 20), 2)
  for w = 1, 3 do fits(list, w, 2) end
end
do
  -- The half-height limit includes both borders and the footer. Keep the
  -- cursor in view as a single stream of commands scrolls past its headings.
  local actions, ran = {}, nil
  for i = 1, 80 do
    local label = ("Command %02d"):format(i)
    actions[i] = { label = label, key = i == 1 and "F8" or nil, section = i <= 40 and "First" or "Second",
      run = function() ran = label end }
  end
  local page = ui.app{ body = ui.label{ text = "Underneath" }, actions = actions }
  page:handle("palette")
  local menu = page.pages[1]
  local function draw(w, h)
    local frame = page:frame(w, h)
    local top, bottom, row, col
    for i, styled in ipairs(frame) do
      local line = plain(styled)
      eq(ui.width(line), w)
      if line:find("╭", 1, true) then top = i end
      if line:find("╰", 1, true) then bottom = i end
      local pos = line:find("❯ " .. menu.focus:current().label, 1, true)
      if pos then row, col = i, ui.width(line:sub(1, pos - 1)) + 3 end
    end
    assert(row, "Selection scrolled out of the card")
    eq(top and bottom - top + 1 or menu.height, math.floor(h / 2), "Actions height at " .. h)
    return row, col
  end
  for _, size in ipairs({ { 46, 24 }, { 140, 81 } }) do
    local w, h = size[1], size[2]
    local list = menu.focus
    page:handle("first")
    local y = draw(w, h)
    local frame, caret = page:frame(w, h)
    local first = y - ui.section_height
    local bar = assert(list.bar)
    local thumb = assert(plain(frame[first]):find("█", 1, true))
    local bx = ui.width(plain(frame[first]):sub(1, thumb - 1)) + 1
    local last, middle = first + bar.height - 1, first + math.floor(bar.height / 2)
    local footer = menu.footer_offset
    assert(plain(frame[first]):find("─ █", 1, true), "A blank cell separates the rule and thumb")
    assert(plain(frame[y]):find("F8 " .. (bar.last > ui.section_height and "█" or "│"), 1, true),
      "One blank cell separates shortcuts and the scrollbar")
    page:handle("click", y + 1, bx - 1)
    page:handle("release", y + 1, bx - 1)
    eq(list.index, 1, "The scrollbar gap is outside the row hit area")
    eq(ran, nil)
    assert(plain(frame[last + 1]):match("│%s+│"), "One blank row above Actions help")
    assert(frame[last + 2]:find("\27%[3[;%d]*mCommand 01"), "Italic help immediately follows the gap")
    assert(plain(frame[last + 3]):match("│%s+│"), "One-line help keeps its bottom padding")
    page:handle("click", last + 1, bx)
    page:handle("release", last + 1, bx)
    eq(ran, nil, "The help gap is outside the list and scrollbar")
    eq(bar.count, #list.rows + 3 * #list.sections - 1, "Headings and gaps count toward the thumb length")
    eq(bar.first, 1)
    eq(bar.size, math.max(1, math.floor(bar.height ^ 2 / bar.count + 0.5)))
    assert(not plain(table.concat(frame, "\n")):find("%+%d+ more"))
    page:handle("click", first, bx)
    page:handle("drag", middle, bx)
    draw(w, h)
    assert(list.bar.first > 1 and list.bar.last < bar.height)
    page:handle("drag", last, bx)
    page:handle("release", last, bx)
    draw(w, h)
    eq(list.bar.last, bar.height)
    eq(list.line_top, bar.count - bar.height + 1)
    page:handle("click", first, bx)
    page:handle("release", first, bx)
    draw(w, h)
    eq(list.line_top, 1, "Click the track to return to the top")
    list:select(40)
    draw(w, h)
    page:handle("down")
    draw(w, h)
    eq(list.index, 41)
    eq(list.lines[list.line_of[41] - ui.section_height].title, "Second")
    local gap = list.line_of[41] - list.line_top - ui.section_height
    eq(list:row_at(gap, 1), nil, "A group gap is not a command")
    assert(plain(page:frame(w, h)[first + gap - 1]):match("│%s+[│█]"), "Blank line before the next heading")
    page:handle("up")
    eq(list.index, 40)
    page:handle("tab")
    draw(w, h)
    eq(list.index, 41)
    page:handle("backtab")
    draw(w, h)
    eq(list.bar.first, 1)
    page:handle("last")
    draw(w, h)
    eq(list.bar.last, bar.height)
    page:handle("insert", "Command 69")
    local _, filtered_caret = page:frame(w, h)
    eq(filtered_caret, caret)
    eq(menu.footer_offset, footer)
    eq(list.bar, nil)
    page:handle("insert", "zzz")
    page:frame(w, h)
    eq(list.bar, nil)
    eq(menu.footer_offset, footer)
    page:handle("clear")
    eq(ran, nil)
    page:handle("first")
  end
  local y, x = draw(140, 81)
  page:handle("down")
  local moved = page:frame(140, 81)
  eq(menu.focus.index, 2)
  assert(plain(moved[y + 1]):find("❯ Command 02", 1, true))
  assert(table.concat(moved):find("\27%[3[;%d]*mCommand 02"), "Help stays italic when selection moves")
  eq(ran, nil)
  page:handle("first")
  page:handle("wheel_down", y, x)
  eq(menu.focus.index, 4)
  draw(46, 20)
  page:handle("page_down")
  assert(menu.focus.index > 4)
  y, x = draw(46, 20)
  local before = menu.focus.index
  page:handle("click", y - 1, x)
  eq(menu.focus.index, before - 1)
  page:handle("drag", y, x)
  eq(menu.focus.index, before)
  page:handle("release", y, x)
  eq(ran, nil, "Dragging across commands never runs one")
  draw(32, 12)
  page:handle("tab")
  eq(menu.focus:current().label, "Command 41")
  draw(32, 8)
  page:handle("backtab")
  eq(menu.focus:current().label, "Command 01")
  page:handle("insert", "Command 7")
  y, x = draw(48, 22)
  eq(menu.focus:current().label, "Command 70")
  eq(ran, nil)
  page:handle("insert", "9")
  y, x = draw(48, 22)
  eq(#menu.focus.rows, 1)
  page:handle("click", 1, 1)
  eq(ran, nil, "An outside click misses the card")
  page:handle("click", y, x)
  eq(ran, nil)
  page:handle("release", y, x)
  eq(ran, "Command 79")
  eq(#page.pages, 0)
  local short = ui.app{ body = ui.label{ text = "Short" }, actions = { actions[1] } }
  short:palette{ title = "Commands" }
  local compact = plain(table.concat(short:frame(80, 19), "\n"))
  assert(compact:match("First ─[^\n]*\n[^\n]*Command 01"), "A tight menu keeps the heading with its command")
  eq(short.pages[1].focus:row_at(2, 4), 1)
  short:frame(80, 90)
  eq(short.pages[1].focus:row_at(2, 4), nil)
  eq(short.pages[1].focus:row_at(3, 4), 1)
  eq(short.pages[1].focus.bar, nil)
  assert(short.pages[1].height + 2 < 45, "A short menu only uses its content height")
end
do
  -- Explicit actions retain their placement, while an option or a hint can
  -- supply the state. Selected, unselected and recent rows share the ink.
  local hidden = ui.checkbox{ label = "Hidden", shortcut = "Ctrl+H", action = "hidden" }
  local page = ui.app{ body = ui.label{ text = "Files" }, option_strip = ui.option_strip{ hidden },
    actions = { { label = "Hidden", key = "Ctrl+H", action = "hidden", section = "View" } },
    hints = { { "F7", "Legend", checked = true, action = "legend" } },
    shortcuts = { { "F7", "Show or hide the legend", alias = "Ctrl+L" } } }
  for _, checked in ipairs{ false, true } do
    local ink = "1;" .. (checked and ui.theme.success or ui.theme.warning)
    local footer = table.concat(page:frame(120, 42), "\n")
    assert(footer:find(ui.paint(ink, "⌃H"), 1, true) and plain(footer):find("⌃H Hidden", 1, true))
    page:handle("palette")
    local frame = table.concat(page:frame(120, 42), "\n")
    assert(not frame:find("○", 1, true) and not frame:find("●", 1, true))
    assert(frame:find("\27%[" .. ink .. "[%d;]*m⌃H\27"), "Selected toggle in Actions")
    assert(frame:find("\27%[1;" .. ui.theme.success .. "[%d;]*mF7 · ⌃L\27"), "Toggle alias in Actions")
    eq(page.pages[1].focus:current().label, "Hidden")
    page:handle("open")
    eq(hidden.checked, not checked)
  end
end
do
  -- A long shortcut description stays searchable beyond the two lines shown.
  local page = ui.app{
    body = ui.label{ text = "Files" },
    hints = { { "F4", "Edit", action = "edit" } },
    shortcuts = { { "F4", string.rep("Open the selected file ", 8) .. "externally" } },
  }
  page:handle("palette")
  page:frame(42, 18)
  local menu = page.pages[1]
  local explanation = menu.body[2]
  local list_box, help_box = menu.boxes[1], menu.boxes[2]
  eq(help_box.y - list_box.y - list_box.h, 1, "Wrapped help has a blank row above it")
  eq(#explanation.lines, 2)
  assert(explanation.lines[2][1][1]:find("…", 1, true))
  page:handle("insert", "externally")
  page:frame(42, 18)
  eq(menu.focus:current().label, "Edit")
end
do
  -- ui.lines splits with plain finds: no pattern characters, empty pieces on request.
  local parts = ui.lines("a.b\n\n%c\n")
  eq(#parts, 2, "lines count")
  eq(parts[2], "%c", "lines keep pattern characters")
  eq(#ui.lines("a\n\nb", nil, true), 3, "lines keep empty")
  eq(#ui.lines("x\n", nil, true), 2, "lines keep a trailing empty piece")
  local fields = ui.lines("p1\0fcwd\0n/tmp\0", "\0")
  eq(#fields, 3, "lines split NUL fields")
  eq(fields[3], "n/tmp")
  eq(#ui.lines(""), 0, "lines of empty text")
  eq(#ui.lines(nil), 0, "lines of nil")
end
do
  local pending, submitted = {}, nil
  local host = { exec = { start = function(argv)
    local job = { query = argv[2] }
    function job:running() return not self.answer end
    function job:kill() self.killed, self.answer = true, {} end
    function job:wait() return self.answer end
    pending[#pending + 1] = job
    return job
  end } }
  local owner = ui.app{ body = ui.label{ text = "" }, host = host }
  local passes = os.clock()
  local function pass()
    passes = passes + 1
    owner:poll_work(passes)
  end
  local function reply(i, matches)
    pending[i].answer = { matches = matches }
    pass()
  end
  owner:prompt{ title = "Copy to Files pane", label = "Destination directory", verb = "&Open pane",
    placeholder = "Path or ssh://host/path", help = { { icon = "↗", label = "From", value = "/project/source" } },
    complete = function(value)
      return { key = { "matches", value }, keep = 0,
        fetch = function(exec) return exec({ "look", value }).matches end }
    end,
    accepted = function(value) submitted = value end }
  local dialog = owner.pages[1]
  local input = dialog.focus
  local function row(frame, text)
    for i, line in ipairs(frame) do if plain(line):find(text, 1, true) then return i end end
    error("Missing " .. text .. "\n" .. plain(table.concat(frame, "\n")))
  end
  local saved_depth = ui.color_depth()
  ui.set_color_depth(24)
  for _, width in ipairs{ 42, 90 } do
    local frame = owner:frame(width, 20)
    for _, line in ipairs(frame) do eq(ui.width(plain(line)), width) end
    local title = row(frame, "Copy to Files pane")
    assert(frame[title]:find("\27%[1[;m]"), "Bold prompt title")
    local label = row(frame, "Destination directory")
    eq(label, title + 1)
    eq(frame[title]:find(ui.theme.raised, 1, true), nil, "Heading uses the border background")
    assert(frame[label]:find(ui.theme.raised, 1, true), "Body keeps its raised background")
    eq(row(frame, "Tab complete"), label)
    eq(row(frame, "› Path or ssh://host/path"), label + 1)
    eq(row(frame, "╰─ ↗ From  /project/source"), label + 3)
    eq(row(frame, "[ Cancel ] [ Open pane ]"), label + 5)
    assert(plain(frame[title]):match("╭─ Copy to Files pane .-╮"), "Title sits in the frame")
    assert(not plain(table.concat(frame)):find("├─", 1, true))
    assert(not plain(frame[label + 4]):gsub("│", ""):find("%S"), "Empty row before buttons")
  end
  ui.set_color_depth(saved_depth)
  local function settle()
    dialog:animate({}, os.clock() + 1)
    return owner:frame(90, 20)
  end
  owner:handle("insert", "a")
  owner:handle("insert", "l")
  eq(#pending, 0, "Typing does not run a lookup on each key")
  local before = row(settle(), "› al")
  row(settle(), "Looking…")
  eq(#pending, 0, "Drawing does not run a lookup")
  pass()
  eq(#pending, 1)
  eq(pending[1].query, "al")
  local matches = { { value = "alpha/" }, { value = "alpine/" } }
  reply(1, matches)
  eq(row(owner:frame(90, 20), "› al"), before, "Suggestions leave the field in place")
  owner:handle("down")
  owner:handle("tab")
  eq(input.value, "alpine/", "Tab accepts the highlighted match")
  eq(submitted, nil)
  owner:handle("undo")
  eq(input.value, "al")
  owner:handle("tab")
  pass()
  eq(#pending, 2, "Tab bypasses the debounce")
  owner:handle("insert", "x")
  owner:handle("backspace")
  eq(pending[2].killed, true, "A newer edit drops the lookup")
  settle()
  pass()
  eq(input.value, "al")
  reply(3, matches)
  local frame = owner:frame(42, 15)
  local y = row(frame, "alpine/")
  eq(input.value, "al")
  eq(dialog.focus, input)
  owner:handle("click", y, 6)
  eq(input.value, "alpine/", "Mouse acceptance is field-relative")
  owner:handle("tab")
  pass()
  reply(4, { { value = "alpine/src/" } })
  eq(input.value, "alpine/src/", "Tab can await an outstanding result")
  local copied
  input.on_copy = function(_, text) copied = text return true end
  owner:handle("select_all")
  owner:frame(38, 5)
  input:handle("copy")
  eq(copied, "alpine/src/", "Copy excludes the label, prompt and help")
  owner:handle("open")
  eq(submitted, "alpine/src/")
end
do
  -- Keep one form live for the entire operation, including cleanup.
  local job = { busy = true, running = function(self) return self.busy end, wait = function() return true end }
  local owner = ui.app{ host = { exec = { start = function() return job end } }, body = ui.label{ text = "" } }
  local starts, finished = 0, false
  owner:prompt{ title = "Copy", label = "Destination", value = "/out", verb = "C&opy",
    run = function(work, value)
      starts = starts + 1
      eq(value, "/out")
      work:step("Copying beta", 1, 2)
      work:log("alpha")
      assert(work.exec({ "pending" }))
      assert(work.cancelled)
      finished = true
      return "Cancelled · 1 of 2 copied"
    end }
  local dialog = owner.pages[1]
  local input = dialog.focus
  local motion = ui.motion_enabled()
  ui.set_motion(false)
  owner:frame(80, 20)
  owner:handle("open")
  local op = dialog.operation
  assert(op and input.disabled and op.verb.disabled and not op.cancel_button.disabled)
  owner:handle("accelerator", "o")
  owner:handle("insert", "ignored")
  eq(input.value, "/out")
  eq(starts, 1)
  for _, size in ipairs{ { 80, 20 }, { 38, 12 }, { 32, 6 } } do
    local frame = owner:frame(size[1], size[2])
    local text = plain(table.concat(frame, "\n"))
    assert(text:find("■ Cancel", 1, true) and text:find("50%", 1, true), text)
    if size[2] > 6 then assert(text:find("✓ alpha", 1, true), text) end
    for y, line in ipairs(frame) do
      local at = plain(line):find("[ Copy ]", 1, true)
      if at then owner:handle("click", y, ui.width(plain(line):sub(1, at - 1)) + 2) end
    end
    eq(starts, 1)
  end
  for y, line in ipairs(owner:frame(80, 20)) do
    local at = plain(line):find("[ ■ Cancel ]", 1, true)
    if at then owner:handle("click", y, ui.width(plain(line):sub(1, at - 1)) + 2) end
  end
  assert(op.cancelled and not finished)
  eq(owner.pages[1], dialog, "Cancel lets the active step unwind")
  job.busy = false
  op:poll(os.clock())
  assert(finished)
  assert(plain(table.concat(owner:frame(80, 20))):find("Cancelled · 1 of 2 copied", 1, true))
  op:poll(os.clock() + 2)
  eq(#owner.pages, 0)
  ui.set_motion(motion)
end
do
  local owner = ui.app{ body = ui.label{ text = "Background" } }
  local saved
  owner:prompt{ title = "New note", label = "Title", verb = "Create",
    run = function(_, value)
      if value == "Draft" then return nil, "No permission to write notes here. Check folder permissions." end
      saved = value
      return "Created"
    end }
  owner:frame(38, 12)
  owner:handle("text", "Draft")
  owner:handle("open")
  for _, width in ipairs{ 38, 112 } do
    local text = plain(table.concat(owner:frame(width, 12), "\n"))
    assert(text:find("Draft") and text:find("No permission") and text:find("permissions%.") and
      text:find("permissions%.") < text:find("Cancel"), text)
    eq(owner.pages[1].focus.value, "Draft")
  end
  owner:handle("text", "2")
  assert(not plain(table.concat(owner:frame(38, 12))):find("permission"))
  owner:handle("open")
  eq(saved, "Draft2")
end
do
  -- Bounds are outer sizes in pane cells, including the border.
  local owner = ui.app{ body = ui.label{ text = "" } }
  local function check_bounds(w, h, width, height)
    local frame = owner:frame(w, h)
    local top, bottom
    for y, row in ipairs(frame) do
      local line = plain(row)
      local edge = line:match("╭.*╮")
      if edge then
        top = y
        eq(ui.width(edge), width, "Outer dialog width")
        eq(ui.width(line:match("^(.-)╭")), math.floor((w - width) / 2), "Horizontal centering")
      elseif line:find("╰", 1, true) then bottom = y end
    end
    eq(top, math.floor((h - height) / 2) + 1, "Vertical centering")
    eq(bottom - top + 1, height, "Outer dialog height")
    return frame
  end
  local submitted
  owner:prompt{ title = "Resize", label = "Field", value = "ok", verb = "Save",
    min_width = 50, min_height = 30, max_width = "75%", max_height = "80%",
    accepted = function(value) submitted = value end }
  check_bounds(160, 80, 120, 30)
  check_bounds(60, 34, 50, 30)
  check_bounds(40, 12, 40, 12)
  local frame = check_bounds(103, 60, 77, 30)
  for y, row in ipairs(frame) do
    local at = plain(row):find("[ Save ]", 1, true)
    if at then owner:handle("click", y, ui.width(plain(row):sub(1, at - 1)) + 2) end
  end
  eq(submitted, "ok", "Click after resizing a percentage-sized dialog")
  local details = {}
  for i = 1, 90 do details[i] = "Detail " .. i end
  owner:confirm("Review", function() end, { detail = details, max_width = 100, max_height = "70%" })
  check_bounds(160, 51, 100, 35)
  check_bounds(80, 31, 80, 21)
  owner:handle("quit")
  owner:card(ui.app{ body = ui.label{ text = "Small" } }, function() return 22, 3, true end,
    { min_width = 50, min_height = 30 })
  check_bounds(120, 40, 50, 30)
  check_bounds(48, 17, 48, 17)
  owner:pop()
end
do
  -- Item operations keep the same source rows through lookup, resize and copy.
  local job = { busy = true, running = function(self) return self.busy end, wait = function() end }
  local owner = ui.app{ host = { exec = { start = function() return job end } }, body = ui.label{ text = "" } }
  ui.item_prompt(owner, {
    title = "Copy files", source_label = "From", source = "~/.dotfiles", label = "Destination", verb = "C&opy",
    items = { { id = 1, label = "AGENTS.md" }, { id = 2, label = "install.sh" }, { id = 3, label = "README.md" } },
    complete = function()
      return { { value = "/Applications/" }, { value = "/bin/" }, { value = "/cores/" }, { value = "/dev/" } }
    end,
    run = function(work, value)
      eq(value, "/bin/")
      work:step("Copying AGENTS.md", 1, 3)
      work:log("AGENTS.md")
      work:step("Copying install.sh", 2, 3)
      work:log("install.sh")
      work:step("Copying README.md", 2, 3)
      work.exec({ "pending" })
      work:step("Copying README.md", 3, 3)
      work:log("README.md", true)
      return "Copy · 2 of 3 completed", { "README.md already exists" }
    end,
  })
  local page = owner.pages[1]
  local input = page.focus
  local function render(w, h)
    return plain(table.concat(owner:frame(w, h or 24), "\n"))
  end
  local first = render(50)
  owner:handle("insert", "/")
  page:animate({}, os.clock() + 1)
  render(50)
  local narrow = render(50)
  eq(select(2, first:sub(1, first:find("Destination")):gsub("\n", "")),
    select(2, narrow:sub(1, narrow:find("Destination")):gsub("\n", "")), "Suggestions expand down")
  assert(narrow:match("From.-~/%.dotfiles.-AGENTS%.md.-install%.sh.-README%.md.-Destination.-/dev/"), narrow)
  for _, width in ipairs{ 51, 90 } do
    local wide = render(width)
    assert(wide:match("Copy files[^\n]*3 items") and wide:match("From[^\n]*│[^\n]*Destination"), wide)
    assert(wide:match("AGENTS%.md[^\n]*│[^\n]*/bin/"), wide)
  end
  owner:handle("down")
  owner:handle("tab")
  eq(input.value, "/bin/")
  owner:handle("open")
  eq(owner.pages[1], page)
  assert(input.disabled and page.operation.verb.disabled and not page.operation.cancel_button.disabled)
  for _, size in ipairs{ { 90, 24 }, { 50, 24 }, { 40, 12 }, { 40, 6 } } do
    local text = render(size[1], size[2])
    assert(text:find("67%", 1, true) and text:find("2 of 3", 1, true) and text:find("■ Cancel", 1, true), text)
    if size[2] == 24 then
      assert(text:match("✓ AGENTS%.md.-✓ install%.sh.-› README%.md"), text)
      assert(not text:find("/Applications/", 1, true))
    end
  end
  job.busy = false
  page.operation:poll(os.clock())
  for _, size in ipairs{ { 90, 24 }, { 40, 12 }, { 40, 6 } } do
    local text = render(size[1], size[2])
    assert(text:find("README.md already exists", 1, true) and text:find("[ Close ]", 1, true), text)
  end
  assert(render(90):find("× README.md", 1, true))
  owner:handle("quit")
  eq(#owner.pages, 0)
end
do
  -- Confirmation: a centred card over the faint view, adjacent buttons, Cancel first.
  local list = ui.list{ items = { "alpha", "beta" } }
  local owner = ui.app{ body = list, focus = list, hints = { ui.actions_hint } }
  local accepted = 0
  local function ask()
    owner:confirm({ "Delete install.sh?", "The file will be deleted permanently permanently permanently." },
      function() accepted = accepted + 1 end, { verb = "Delete", danger = true })
  end
  ask()
  for _, size in ipairs({ { 46, 14 }, { 90, 28 }, { 160, 14 }, { 24, 6 } }) do
    local frame = owner:frame(size[1], size[2])
    local text = plain(table.concat(frame, "\n"))
    for _, line in ipairs(frame) do eq(ui.width(plain(line)), size[1]) end
    assert(text:find("Delete install.sh?", 1, true), text)
    assert(text:find("[ Cancel ] [ Delete ]", 1, true), "buttons sit side by side\n" .. text)
    assert(not text:find("permane\n", 1, true), "details wrap at words")
  end
  local frame = owner:frame(90, 28)
  assert(frame[1]:find(ui.theme.faint, 1, true), "the view underneath is faint")
  assert(table.concat(frame):find(ui.theme.button, 1, true), "Cancel starts focused")
  owner:handle("open")
  eq(accepted, 0, "Enter on Cancel cancels")
  eq(#owner.pages, 0)
  ask()
  owner:handle("quit")
  eq(#owner.pages, 0, "Esc cancels")
  eq(accepted, 0)
  ask()
  owner:frame(90, 28)
  owner:handle("accelerator", "d")
  eq(accepted, 1, "Alt+D runs the verb")
  ask()
  frame = owner:frame(90, 28)
  for y, line in ipairs(frame) do
    local at = plain(line):find("[ Delete ]", 1, true)
    if at then owner:handle("click", y, ui.width(plain(line):sub(1, at - 1)) + 3) end
  end
  eq(accepted, 2, "clicking the verb button runs it")
  owner:confirm({ "Replace?", "first", "second", "third", "final warning" },
    function() accepted = accepted + 1 end, { verb = "Replace", danger = true })
  owner:frame(34, 5)
  for _ = 1, 3 do owner:handle("page_down") end
  assert(plain(table.concat(owner:frame(34, 5))):find("final warning", 1, true))
  owner:frame(12, 4)
  owner:handle("accelerator", "r")
  eq(accepted, 2, "A cramped dialog cannot trigger its hidden action")
  owner:pop()
  owner:confirm("Plain question?", function() accepted = accepted + 1 end)
  assert(plain(table.concat(owner:frame(60, 12), "\n")):find("[ OK ]", 1, true), "the two-argument form still works")
  owner:pop()
end
do
  -- Footer: drop by priority, "⌃P Actions", a two-row cap on short panes and one key notation.
  local saved_mac = ui.mac
  ui.mac = false
  eq(ui.key_label("Ctrl+Space → B"), "⌃Space → B")
  eq(ui.key_label("Enter"), "↵")
  eq(ui.key_label("⎋"), "Esc")
  eq(ui.key_label("Alt+H"), "Alt+H")
  ui.mac = true
  eq(ui.key_label("Alt+H"), "⌥H")
  ui.mac = false
  local hints = { ui.actions_hint, { "F2", "Path" }, ui.refresh_hint, { "F4", "Edit" }, { "F8", "Delete", "danger" },
    { "⌃C", "Copy", priority = 3 }, { "⌃V", "Send", priority = 3 }, { "/", "Search", reminder = true }, ui.close_hint }
  local narrow = footer_lines(46, { hints = hints, wrap = true, height = 14, max_lines = 13 })
  narrow = plain(table.concat(narrow, "\n"))
  assert(narrow:find("⌃P Actions", 1, true), narrow)
  assert(narrow:find("⌃R Refresh", 1, true) and narrow:find("Esc Close", 1, true), narrow)
  assert(not narrow:find("⌃V Send", 1, true), "optional hints go first")
  local tight = plain(table.concat(footer_lines(36, { hints = hints, wrap = true, height = 14, max_lines = 13 }), "\n"))
  assert(not tight:find("Send", 1, true) and tight:find("F8 Delete", 1, true) and tight:find("Esc Close", 1, true), tight)
  assert(not narrow:find("…", 1, true), narrow)
  eq(#ui.footer(30, { hints = hints, wrap = true, height = 14, max_lines = 13 }), 2, "short panes cap the footer at two rows")
  eq(#ui.footer(30, { hints = hints, wrap = true, height = 30, max_lines = 29 }), 2, "every pane caps optional hints at two rows")
  local wide = plain(footer_lines(200, { hints = hints, wrap = true, height = 14 })[1])
  assert(wide:find("⌃P Actions", 1, true) and wide:find("⌃V Send", 1, true), wide)
  -- Root screens gain Esc Close; pushed pages and opted-out apps do not.
  local root = ui.app{ body = ui.label{ text = "x" }, hints = { ui.actions_hint } }
  assert(plain(table.concat(root:frame(60, 6), "\n")):find("Esc Close", 1, true))
  local page = root:push(ui.app{ body = ui.label{ text = "y" }, hints = { ui.actions_hint } })
  assert(not plain(table.concat(root:frame(60, 6), "\n")):find("Esc Close", 1, true))
  root:pop()
  root.close_hint = false
  assert(not plain(table.concat(root:frame(60, 6), "\n")):find("Esc Close", 1, true))
  ui.mac = saved_mac
end
do
  -- Design tokens: colour tiers, regular key ink, one section style, no underlined headings.
  local saved = ui.color_depth()
  ui.set_color_depth(16)
  eq(ui.theme.raised, "", "raised has no fill on 16 colours")
  eq(ui.style{ fg = "cyan", fg256 = 45, fg24 = "#00d7ff" }, "36")
  ui.set_color_depth(256)
  eq(ui.theme.raised, "48;5;235")
  eq(ui.style{ fg = "cyan", fg256 = 45, fg24 = "#00d7ff" }, "38;5;45")
  ui.set_color_depth(24)
  eq(ui.style{ fg = "cyan", fg256 = 45, fg24 = "#00d7ff" }, "38;2;0;215;255")
  eq(ui.style{ bg = "black", bg256 = 235 }, "48;5;235", "truecolor falls back to the 256 variant")
  ui.set_color_depth(saved)
  for _, role in ipairs({ "faint", "raised", "selection_inactive", "border", "border_focus", "key", "table_heading",
    "chart_1", "chart_2", "chart_3", "chart_4", "series_1", "series_6" }) do
    assert(ui.theme[role], "missing role " .. role)
  end
  assert(not ui.theme.heading:find("4"), "headings are not underlined")
  eq(ui.table_heading_style, ui.theme.table_heading)
  local row = footer_lines(80, { hints = { ui.actions_hint, { "Tab", "Views", "info" },
    { "F8", "Delete", "danger" }, ui.close_hint } })[1]
  assert(row:find(ui.paint(ui.theme.key, "⌃P"), 1, true), "Actions uses the key ink")
  assert(row:find(ui.paint(ui.theme.key, "Tab"), 1, true), "regular actions share the key ink")
  assert(row:find(ui.paint("1;" .. ui.theme.danger, "F8"), 1, true), "destructive keys keep danger")
  assert(row:find(ui.paint(ui.theme.key, "Esc"), 1, true), "Close is not destructive")
  local heading = plain(ui.compose(ui.heading{ title = "Pinned", inset = " ", detail = "2" }, 20, 1)[1])
  eq(heading, " Pinned ────────── 2")
  eq(ui.width(heading), 20)
  local title = ui.section{ title = "Pinned" }
  local frame = title:draw(12)
  eq(plain(frame[1]), "Pinned ─────")
  eq(plain(frame[2]), string.rep(" ", 12))
  eq(#title:draw(12, 1), 1)
  local body = ui.column{ title, ui.list{ items = { "First" } }, ui.label{ text = "Footer" } }
  for _, h in ipairs({ 4, 3, 4 }) do
    local boxes = {}
    ui.layout(body, boxes, 1, 1, 30, h)
    eq(boxes[1].h, h - 2)
    eq(boxes[2].h, 1)
    eq(boxes[3].y, h)
  end
  local table_body = ui.column{ title, ui.table{
    columns = { { title = "Name", key = "name" } },
    items = { { name = "A" }, { name = "B" }, { name = "C" } },
  } }
  for _, h in ipairs({ 6, 5, 4, 6 }) do
    local boxes = {}
    ui.layout(table_body, boxes, 1, 1, 30, h)
    eq(boxes[1].h, h < 6 and 1 or 2)
    eq(boxes[2].h, math.min(h - 1, 4))
  end
  local group = ui.grouped_list{ items = { "a" }, groups = { { id = "g", title = "Group" } }, group_of = function() return "g" end }
  eq(plain(group:draw(12, 3, true)[1]), " Group ─────")
end
do
  local bytes = "\27p\27P\27[112;3u\27[27;3;112~\27" .. "4p\27OP\27[1;4D\27[200~x\27p\27[201~"
    .. "\27[<35;7;12M\27[<4;9;4M\27[<4;9;4m\27[<32;10;2M\27"
  local offset, read = 0, io.read
  io.read = function()
    offset = offset + 1
    if offset <= #bytes then return bytes:sub(offset, offset) end
  end
  local next_key = ui.input({ OP = "help", ["[1;4D"] = "select_word_left" },
    { text = "utf8", idle = "idle", bracketed_paste = true })
  local function expect(action, value)
    local key, text = next_key()
    eq(key, action)
    eq(text, value)
  end
  for _ = 1, 4 do expect("accelerator", "p") end
  expect("accelerator", "4")
  expect("text", "p")
  expect("help")
  expect("select_word_left")
  expect("idle")
  expect("insert", "x\27p")
  local function mouse(name, row, col)
    local key, y, x = next_key()
    eq(key, name)
    eq(y, row)
    eq(x, col)
  end
  expect(nil) -- SGR motion with no button down produces no action.
  mouse("shift_click", 4, 9)
  mouse("release", 4, 9)
  mouse("drag", 2, 10)
  expect("quit")
  io.read = read
end
do
  local text, at, letter = ui.caption("魚 && Chips &2 &")
  eq(text, "魚 & Chips 2 &")
  eq(at, text:find("2", 1, true))
  eq(letter, "2")
  local toggled, accepted = 0, 0
  local option = ui.checkbox{ label = "&Hidden", shortcut = "F7", action = "show_hidden", on_change = function() toggled = toggled + 1 end }
  local tabs = ui.tabs{ focusable = false, items = { "&Files", "Git &Log" },
    options = function(self) if self.index == 1 then return { option } end end }
  local app = ui.app{ body = tabs, option_strip = tabs, shortcuts = { { "Ctrl+P", "Actions" } },
    keys = { F2 = "save", F7 = "show_hidden" },
    hints = { { "F2", "&Save", "success", action = "save" } },
    on_key = function(_, key) if key == "save" then accepted = accepted + 1 return true end end }
  for _, width in ipairs({ 14, 80 }) do
    local lines = app:frame(width, 8)
    eq(plain(lines[1]):find("&", 1, true), nil)
    eq(ui.width(plain(lines[1])), width)
    local mark = "1;4;" .. ui.theme.tab_text .. ";" .. ui.theme.tab_background
    eq(lines[1]:find(ui.paint(mark, "F"), 1, true) ~= nil, true, "Active accelerator inherits tab colours")
    if width == 80 then
      eq(lines[1]:find(ui.paint(ui.theme.accelerator, "L"), 1, true) ~= nil, true)
      eq(plain(table.concat(lines)):find("&", 1, true), nil)
    end
    for _, letter in ipairs({ "H", "S" }) do
      eq(table.concat(lines):find(ui.paint(ui.theme.accelerator, letter), 1, true), nil, "Plain footer " .. letter)
      eq(app:handle("accelerator", letter:lower()), false)
    end
    eq(app:handle(app:binding("F7")), true)
    eq(app:handle("accelerator", "l"), true)
    eq(tabs.index, 2)
    app:frame(width, 8)
    eq(app:handle("accelerator", "h"), false, "Inactive tab option")
    app:handle("accelerator", "f")
  end
  eq(toggled, 2)
  option.disabled = true
  eq(option:draw(20, 1)[1]:find(ui.paint(ui.theme.accelerator, "H"), 1, true), nil)
  eq(app:handle("accelerator", "h"), false)
  option.disabled, option.hidden = false, true
  eq(app:handle("accelerator", "h"), false)
  eq(accepted, 0)
  app:frame(80, 8)
  for _, hit in ipairs(app.footer_hits) do
    if hit.action == "save" then app:handle("click", app.footer_offset + hit.row, hit.last) end
  end
  eq(accepted, 1)
  app:handle("palette")
  app:frame(50, 8)
  app:handle("accelerator", "l")
  eq(tabs.index, 1)
  app:handle("quit")
  app:confirm("Proceed?", function() accepted = accepted + 1 end)
  app:frame(50, 8)
  app:handle("accelerator", "s")
  eq(accepted, 1, "Dialog owns accelerators")
  app:handle("accelerator", "o")
  eq(#app.pages, 0)
  eq(accepted, 2)
  for _, verb in ipairs({ "Create", "&Create" }) do
    for _, key in ipairs({ "c", "r" }) do
      local submitted = false
      app:prompt{ verb = verb, accepted = function() submitted = true end }
      local card = table.concat(app:frame(48, 8))
      eq(card:find("\27[" .. ui.theme.accelerator .. ";" .. ui.theme.raised .. "mr", 1, true) ~= nil, true, "Create uses Alt+R")
      app:handle("accelerator", key)
      eq(#app.pages, 0)
      eq(submitted, key == "r")
      submitted = false
      app:confirm("Create?", function() submitted = true end, { verb = verb })
      app:frame(80, 8)
      app:handle("accelerator", key)
      eq(#app.pages, 0)
      eq(submitted, key == "r")
    end
  end
end
do
  local dashboard = ui.app{ body = ui.label{ text = "Dashboard" } }
  local ports = ui.app{ body = ui.label{ text = "Listening ports" } }
  local current, drawn = dashboard, {}
  function dashboard:on_key(key)
    if key == "tab" then current = ports return true end
  end
  local input, fullscreen, render, host = ui.input, ui.full_screen, ui.render, rex
  -- Never change the real tty's input mode when this synthetic page animates.
  rex = { block = { call = function() return { rows = 8, columns = 40 } end } }
  ui.full_screen = function(_, _, run) run() end
  ui.input = function(keys)
    return function()
      if #drawn == 1 then return keys["\9"] end
      return "quit"
    end
  end
  ui.render = function(frame) drawn[#drawn + 1] = plain(frame[1]):match("^%s*(.-)%s*$") end
  dashboard:run(nil, function() return current end)
  ui.input, ui.full_screen, ui.render, rex = input, fullscreen, render, host
  eq(table.concat(drawn, ", "), "Dashboard, Listening ports", "Draw the controller that receives input")
  eq(ports.closed, true)
  eq(dashboard.closed, nil)
end
do
  -- Overlays patch only their own cells, and the page stops animating when they settle.
  -- Times are relative to a far deadline: os.clock() can be anywhere when suites run in parallel.
  local settle = os.clock() + 1000
  local glow = ui.widget({ focusable = true }, {
    draw = function(_, w, h)
      local lines = {}
      for i = 1, h do lines[i] = ("row " .. i .. string.rep(" ", w)):sub(1, w) end
      return lines
    end,
    overlay = function(_, lines, now)
      if now >= settle then return false end
      lines[2] = ("glow" .. string.rep(" ", 40)):sub(1, #lines[2])
      return true
    end,
  })
  local side = ui.label{ text = "side", width = 10 }
  local page = ui.app{ body = ui.row{ side, glow }, hints = { ui.close_hint } }
  local frame = page:frame(30, 8)
  local still = {}
  for i = 1, 8 do still[i] = frame[i] end
  eq(plain(frame[2]):sub(11, 14), "glow", "A full frame includes the overlay")
  eq(page:animating(), true)
  local fresh = page:frame(30, 8)
  eq(page:animate(fresh, settle + 1), true, "A settled overlay restores its drawn cells")
  eq(plain(fresh[2]):sub(1, 20), "          row 2     ")
  eq(page:animating(), false)
  for i = 1, 8 do
    if i ~= 2 then eq(fresh[i], still[i]) end
  end
  eq(page:animate(fresh, settle + 2), false, "An idle overlay pass changes nothing")
  eq(page:animate(fresh, settle - 1), true)
  eq(plain(fresh[2]):sub(11, 14), "glow")
  fresh[2] = "rewritten"
  page:animate(fresh, settle + 1)
  eq(fresh[2], "rewritten", "Leave rows rewritten after layout to the next frame")
  local child = page:push(ui.app{ body = ui.label{ text = "child" } })
  child:frame(30, 8)
  eq(page:animating(), false, "A nested page reports its own motion")
  page:pop()
end
do
  -- The run loop polls input at the frame rate only while something moves.
  local waits, renders, n = {}, 0, 0
  local moving = ui.widget({}, {
    draw = function(_, w, h) local t = {} for i = 1, h do t[i] = string.rep(" ", w) end return t end,
    overlay = function() return n < 3 end,
  })
  local page = ui.app{ body = moving }
  local input, fullscreen, render, host, wait = ui.input, ui.full_screen, ui.render, rex, ui.input_wait
  local fake = { block = { call = function() return { rows = 8, columns = 40 } end }, sleep = function() end }
  rex = fake
  ui.full_screen = function(_, _, run) run() end
  ui.input_wait = function(t) waits[#waits + 1] = t end
  ui.input = function()
    return function()
      n = n + 1
      if n > 6 then return "quit" end
      return "idle"
    end
  end
  ui.render = function() renders = renders + 1 end
  page:run()
  ui.input, ui.full_screen, ui.render, rex, ui.input_wait = input, fullscreen, render, host, wait
  eq(table.concat(waits, ","), "0," .. ui.idle_tenths, "Enter frame mode once and leave it when settled")
  eq(page.closed, true)
end
do
  local rows = { "Go [ci] passed", "Go tests failed" }
  local function text(value) return value end
  eq(ui.match_items(rows, "  PASSED   [ci] go ", text)[1], rows[1])
  eq(#ui.match_items(rows, "passed failed", text), 0)
  eq(#ui.match_items(rows, ".", text), 0)
end
do
  local event = "2024-02-29T00:30:00.250Z"
  local start = 1709166600
  local full = os.date("%Y-%m-%d %H:%M:%S %Z", start)
  local function check_time(now, label, next_change)
    for _, value in ipairs({ event, start + 0.25, "2024-02-28T19:30:00.250-05:00", "2024-02-29T06:15:00.250+0545" }) do
      local shown, due = ui.timestamp(value, { now = now, precise = true })
      eq(shown, label)
      eq(due, next_change)
    end
  end
  -- Strings preserve source precision. Unix seconds have no trailing zeroes.
  local future, due = ui.timestamp(event, { now = start, precise = true })
  eq(future, os.date("%Y-%m-%d %H:%M:%S.250 %Z", start))
  eq(due, start + 1)
  check_time(start + 0.25, "just now", start + 61)
  check_time(start + 60.25, "1m ago", start + 121)
  check_time(start + 3599, "59m ago", start + 3601)
  check_time(start + 3600.25, "1h ago", start + 7201)
  check_time(start + 86400, "23h ago", start + 86401)
  local cutoff = start + 86400.25
  for _, case in ipairs({ { 8, os.date("%y-%m-%d", start) }, { 10, os.date("%Y-%m-%d", start) },
    { 19, full:sub(1, 19) }, { #full - 1, full:sub(1, 19) }, { #full, full } }) do
    local shown, next_change = ui.timestamp(event, { now = cutoff, width = case[1] })
    eq(shown, case[2])
    eq(next_change, nil)
  end
  eq(ui.timestamp(start + 0.25, { now = cutoff, precise = true }), os.date("%Y-%m-%d %H:%M:%S.25 %Z", start))
  eq(ui.timestamp(event, { now = cutoff, precise = true }), future)
  eq(ui.timestamp("2024-02-28T21:00:00.250-03:30", { now = cutoff, precise = true }), future)
  eq(ui.timestamp(event, { now = cutoff, precise = true, width = #future - 1 }), full)
  eq(ui.local_time(event, "%H:%M"), os.date("%H:%M", start))
  for _, pair in ipairs({
    { 1735689600, "2024-12-31T19:00:00-05:00" }, { 1751328000, "2025-07-01T05:45:00+05:45" },
    { 1741503599, "2025-03-09T01:59:59-05:00" }, { 1741503600, "2025-03-09T03:00:00-04:00" },
    { 1762063199, "2025-11-02T01:59:59-04:00" }, { 1762063200, "2025-11-02T01:00:00-05:00" },
  }) do
    local expected = os.date("%Y-%m-%d %H:%M:%S %Z", pair[1])
    eq(ui.local_time(pair[1]), expected)
    eq(ui.local_time(pair[2]), expected)
    eq(ui.timestamp(pair[2], { now = pair[1] + 86400 }), expected)
  end
  for _, raw in ipairs({ "2100-02-29T00:00:00Z", "pending", "2025-01-01T00:00:00", "2025-01-01T00:00:00+24:00",
    "2025-01-01T00:00:00-02:60", "2025-01-01T00:00:00.Z", "log 2025-01-01T00:00:00Z" }) do
    eq(ui.timestamp(raw), raw)
    eq(ui.local_time(raw), nil)
  end
  eq(ui.timestamp(nil), "")
  -- Elapsed time keeps two units and names the second when it next changes.
  for _, case in ipairs({ { -7200, "<1m", 60 }, { 0, "<1m", 60 }, { 59, "<1m", 60 }, { 60, "1m", 120 },
    { 754, "12m", 780 }, { 3599, "59m", 3600 }, { 3600, "1h 00m", 3660 }, { 3900, "1h 05m", 3960 },
    { 86399, "23h 59m", 86400 }, { 86400, "1d 0h", 90000 }, { 187200, "2d 4h", 190800 } }) do
    for _, value in ipairs({ start, "2024-02-29T00:30:00Z", "2024-02-28T19:30:00-05:00" }) do
      local shown, due = ui.elapsed(value, { now = start + case[1] })
      eq(shown, case[2])
      eq(due, start + case[3])
    end
  end
  local shown, change = ui.elapsed(event, { now = start + 60 })
  eq(shown, "<1m", "A fraction of a second counts")
  eq(change, start + 61)
  eq(ui.elapsed(event, { now = change }), "1m")
  for _, raw in ipairs({ "", "pending", "2024-02-30T00:30:00Z", "2024-02-29T00:30:00", {}, false }) do
    eq(ui.elapsed(raw), nil)
  end
  eq(ui.elapsed(nil), nil)
end
do
  local drawn = {}
  local frame = { "tabs", "界ab", "help" }
  local function delta() return ui.frame_delta(frame, drawn, 3, nil, nil, 4) end
  delta()
  eq(delta(), "", "Stable frame emits no terminal bytes")
  frame[2] = "▶abc"
  eq(delta(), "\27[2;1H▶abc", "A changed full-width row is overwritten once")
  frame[2] = ui.paint(ui.style("success"), "界")
  eq(delta(), "\27[2;1H" .. frame[2] .. "\27[K", "Only the stale tail of a shorter styled row is erased")
  frame[2] = nil
  eq(delta(), "\27[2;1H\27[K", "A disappearing row leaves its neighbors alone")
  eq(ui.frame_delta(frame, drawn, 3, 1, 2, 4), "\27[1;2H\27[?25h", "A moving caret needs no text repaint")
end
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
    eq(ui.line(1, { { "│", role } }, { background = "selection" }), ui.paint("37;" .. ui.theme.selection, "│"))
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
ui.set_color_depth(16, {})
eq(ui.selection.background, "100", "16-colour terminals keep the grey selection")
ui.set_color_depth(nil, {})

local calls = 0
local button = ui.button { label = "Save", on_press = function() calls = calls + 1 end }
local skip = ui.button { label = "Disabled", disabled = true, on_press = function() error("disabled button") end }
local check = ui.checkbox { label = "Icons" }
local field = ui.field { prefix = "⌕ ", placeholder = "type" }
local select = ui.selector { items = { "First", "Second", "Third" } }
local box = ui.app {
  body = ui.column { ui.row { height = 1, gap = 1, button, skip, check }, field, select },
  shortcuts = { { "↑↓", "Move through the rows of a list" } },
  hints = { ui.actions_hint },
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
box:handle("palette")
box:frame(20, 6)
box:handle("quit")
eq(#box.pages, 0)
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
do
  local rich = ui.rich_text{ word_wrap = true, paragraphs = { "Changes", ui.field_list{
    { icon = "◐", label = "Effective status", value = { "in progress", { " → ", "muted" }, { "done", "accent" } } },
    { icon = "✓", label = "Satisfied", value = false },
    { icon = "界", label = "Rex block", value = "block:abcd\nsecond", gap = true },
  } } }
  local app = ui.app{ body = rich, focus = rich }
  local frame = app:frame(50, 12)
  local function value_column(row, value)
    local prefix = plain(frame[row]):match("^(.-)" .. value)
    return ui.width(assert(prefix)) + 1
  end
  local col = value_column(2, "in progress")
  eq(value_column(3, "false"), col)
  eq(value_column(5, "block:abcd"), col)
  eq(value_column(6, "second"), col)
  app:handle("click", 5, col)
  app:handle("drag", 6, col + 6)
  app:handle("release", 6, col + 6)
  eq(rich:selected_text(), "block:abcd\nsecond")
  frame = app:frame(18, 18)
  eq(rich:selected_text(), "block:abcd\nsecond")
  eq(plain(frame[2]):find("Effective", 1, true) ~= nil, true)
  for _, w in ipairs({ 1, 2, 8, 18, 55 }) do fits(rich, w, 16) end
  app:handle("select_all")
  eq(rich:selected_text(), "Changes\nEffective status  in progress → done\nSatisfied  false\n\nRex block  block:abcd\nsecond")
end
do
  local rich = ui.rich_text{ word_wrap = true, paragraphs = { ui.field_list{
    { label = "Completed", transition = { before = 8, after = 9 } },
    { label = "Status", transition = { before = "open", after = "done" } },
    { label = "Wide", transition = { before = "界", after = "next" } },
  } } }
  local app = ui.app{ body = rich, focus = rich }
  for _, w in ipairs({ 42, 17 }) do
    local rows = app:frame(w, 12)
    local arrow_column, found = nil, 0
    for y, row in ipairs(rows) do
      local prefix, value = plain(row):match("^(.-)→ (%S+)")
      if prefix then
        local col = ui.width(prefix) + 1
        eq(col, arrow_column or col)
        arrow_column, found = col, found + 1
        app:handle("click", y, col + 2)
        app:handle("drag", y, col + 2 + ui.width(value))
        app:handle("release", y, col + 2 + ui.width(value))
        eq(rich:selected_text(), value)
      end
    end
    eq(found, 3)
  end
  for _, w in ipairs({ 1, 3, 9, 17, 42 }) do fits(rich, w, 12) end
  rich:handle("select_all")
  eq(rich:selected_text(), "Completed  8 → 9\nStatus  open → done\nWide  界 → next")
end
do
  local rich = ui.rich_text{ word_wrap = true, paragraphs = { ui.field_list{
    { label = "Mode", value = "drwxr-xr-x", suffix = "(0755)", style = "accent" },
    { label = "Owner", value = "文", suffix = "(UID 501)" },
    { label = "Group", value = "remote-界-maintainers", suffix = "(GID 20)" },
  } } }
  local app = ui.app{ body = rich, focus = rich }
  for _, w in ipairs({ 52, 33, 26, 20, 52 }) do
    local frame, column, matches = app:frame(w, 24), nil, 0
    for y, row in ipairs(frame) do
      local prefix, suffix = plain(row):match("^(.-)(%b())")
      if prefix then
        local x = ui.width(prefix) + 1
        eq(x, column or x)
        column, matches = x, matches + 1
        app:handle("click", y, x)
        app:handle("drag", y, x + ui.width(suffix))
        app:handle("release", y, x + ui.width(suffix))
        eq(rich:selected_text(), suffix)
        if w == 52 and suffix == "(UID 501)" then
          local start = ui.width(prefix:match("^(.-)文")) + 1
          app:handle("click", y, start)
          app:handle("drag", y, x + ui.width(suffix))
          app:handle("release", y, x + ui.width(suffix))
          eq(rich:selected_text(), "文  (UID 501)")
        end
      end
    end
    eq(matches, 3)
  end
  for _, w in ipairs({ 1, 2, 5, 12, 20, 28, 42, 80 }) do fits(rich, w, 30) end
  rich:handle("select_all")
  eq(rich:selected_text(), "Mode  drwxr-xr-x  (0755)\nOwner  文  (UID 501)\nGroup  remote-界-maintainers  (GID 20)")
end
do
  local rich = ui.rich_text{ word_wrap = true, paragraphs = { ui.field_list{
    { label = "界.lua", cells = { { "+2", "success", align = "right" }, { "−9", "danger", align = "right" }, { "added" } } },
    { label = "long/path/to/a/file.lua", cells = { { "+312", align = "right" }, { "−17", align = "right" }, { "removed" } } },
  } } }
  local app = ui.app{ body = rich, focus = rich }
  for _, width in ipairs({ 80, 34, 24, 80 }) do
    local found, col = 0
    for y, line in ipairs(app:frame(width, 20)) do
      local prefix, status = plain(line):match("^(.-−%d+  )(%a+)")
      if prefix then
        local x = ui.width(prefix) + 1
        eq(x, col or x)
        col, found = x, found + 1
        app:handle("click", y, x)
        app:handle("drag", y, x + #status)
        app:handle("release", y, x + #status)
        eq(rich:selected_text(), status)
      end
    end
    eq(found, 2)
  end
  for _, w in ipairs({ 1, 4, 12, 20 }) do fits(rich, w, 24) end
  rich:handle("select_all")
  eq(rich:selected_text(), "界.lua  +2  −9  added\nlong/path/to/a/file.lua  +312  −17  removed")
end
do
  local reader = ui.rich_text{ word_wrap = true, paragraphs = ui.detail_document{ sections = {
    { title = "Work", items = {
      { column_heading = true, label = "Relation", badge = "Status", value = "Record", icon = "" },
      { id = "first", icon = "←", label = "Blocked by", badge = "Todo", value = "#4 Review request" },
      { id = "second", icon = "→", label = "Blocking", badge = "In progress", value = "#5 Implement\nOwner" },
    } }
  } } }
  local page = ui.app{ body = reader, focus = reader }
  local wide = page:frame(90, 20)
  local col = plain(wide[3]):find("Record", 1, true)
  for i = 4, 5 do
    eq(ui.width(plain(wide[i]):match("^(.-)#")) + 1, col, "Align values under their heading")
  end
  eq(ui.width(plain(wide[6]):match("^(.-)Owner")) + 1, col)
  page:handle("click", 3, col)
  page:handle("release", 3, col)
  eq(reader:current_item(), nil, "A column heading cannot open a record")
  page:handle("click", 5, col)
  page:handle("release", 5, col)
  eq(reader:current_item().id, "second")
  page:handle("up")
  eq(reader:current_item().id, "first")
  local compact = plain(table.concat(page:frame(42, 20), "\n"))
  assert(compact:match("Blocked by +Todo *\n +#4 Review request"), compact)
  eq(reader:current_item().id, "first")
  for _, w in ipairs({ 1, 3, 12, 20, 26, 32, 42, 54, 60, 90 }) do fits(reader, w, 30) end
  reader:handle("select_all")
  eq(reader:selected_text(), "Work\nRelation  Status  Record\nBlocked by  Todo  #4 Review request\nBlocking  In progress  #5 Implement\nOwner")
end
do
  local byline = { "Assigned", { "  ·  27m ago", "muted", keep_together = true } }
  local reader = ui.rich_text{ word_wrap = true, paragraphs = { byline } }
  local lines = reader:draw(18, 4, true)
  eq(plain(lines[1]):match("^%S+"), "Assigned")
  eq(plain(lines[2]):match("^(.-) *$"), "·  27m ago")
  reader:handle("select_all")
  eq(reader:selected_text(), "Assigned  ·  27m ago")
  byline[2].keep_together = false
  reader:set_content({ byline })
  eq(plain(reader:draw(18, 4, true)[2]):match("^(.-) *$"), "ago")
end
do
  local reader = ui.rich_text{ word_wrap = true, scroll_to_items = true, paragraphs = ui.detail_document{ sections = {
    { title = "Notes", paragraphs = { string.rep("Read me\n", 60) .. "Last paragraph" } },
    { title = "Related", items = {
      { id = "first", icon = "→", label = "Conflicts with", badge = "In progress", value = "#1 Other" },
      { id = "second", icon = "●", value = "Start\n" .. string.rep("More\n", 20) .. "Finish" },
      { id = "third", icon = "●", value = "Last item" },
    }, paragraphs = { "End" } },
  } } }
  local function show(key)
    if key then reader:handle(key) end
    return plain(table.concat(reader:draw(32, 10, true), "\n"))
  end
  show()
  show("down")
  eq(reader.top, 2, "Long prose scrolls instead of jumping to the first item")
  eq(reader:current_item(), nil)
  eq(show("up"):find("Notes", 1, true), 1)
  for _ = 1, 60 do
    local text = show("down")
    if text:find("Conflicts with", 1, true) then
      assert(text:find("In progress", 1, true) and not text:find("…", 1, true), text)
      break
    end
  end
  show("down")
  eq(reader:current_item().id, "first")
  show("up")
  eq(reader:current_item(), nil)
  show("down")
  eq(reader:current_item().id, "first")
  show("down")
  eq(reader:current_item().id, "second")
  local start = reader.top
  show("down")
  eq(reader.top, start + 1, "Read the whole of a tall list entry")
  eq(reader:current_item().id, "second")
  for _ = 1, 24 do if show("down"):find("Finish", 1, true) then break end end
  show("down")
  eq(reader:current_item().id, "third")
  local tall = reader.item_list.items[2]
  assert(show("up"):find("Finish", 1, true), "Enter an oversized item from its bottom edge")
  eq(reader:current_item(), tall)
  eq(reader.top, tall.last - reader.page + 1)
  reader:set_content(reader.paragraphs, true)
  assert(show():find("Finish", 1, true), "Refresh keeps the bottom of the selected entry in view")
  tall = reader.item_list.items[2]
  eq(reader:current_item(), tall)
  eq(reader.top, tall.last - reader.page + 1)
  show("up")
  eq(reader.top, tall.last - reader.page)
  show("first")
  for _ = 1, 7 do show("page_down") end
  local offset = reader.top
  assert(tall.first < offset and tall.last > offset + reader.page)
  show("down")
  eq(reader.top, offset + 1, "Paging into a tall item preserves the reading position")
  eq(reader:current_item(), tall)
  table.insert(reader.paragraphs, 1, "New arrival")
  reader:set_content(reader.paragraphs, true)
  show()
  eq(reader.top, offset + 2, "An insertion above the selected entry preserves its relative position")
  eq(reader:current_item().id, "second")
  eq(show("first"):find("New arrival", 1, true), 1)
  eq(reader.top, 1)
  eq(reader:current_item(), nil)
  show("document_end")
  eq(reader.top, #reader.rows - 9)
  show("document_start")
  eq(reader.top, 1)
end
do
  local long = "Run compatibility checks on the full integration build"
  local blocks = ui.detail_document{ title = "Build", byline = "CI", columns = 2,
    fields = { { label = "Status", value = "Running" } },
    sections = {
      { title = "Skipped group", fields = {} },
      { title = "Steps", fields = {
        { icon = "›", label = "Set up", value = "Passed", label_style = "text" },
        { icon = "›", label = long, value = "Running" },
        { icon = "›", label = "Test 界", value = "Queued" } } },
      { title = "Output", paragraphs = { "Started\nWaiting" } },
      { title = "Artifacts", paragraphs = { "build.log" } },
      { title = "Notes", paragraphs = { "Review ✓" } },
      { title = "Follow-up", paragraphs = { "Archive the run" } },
    } }
  local reader = ui.rich_text{ paragraphs = blocks, word_wrap = true }
  local app = ui.app{ body = reader, focus = reader }
  local expected = "Build\nCI\n\nStatus  Running\n\nSteps\nSet up  Passed\n" .. long ..
    "  Running\nTest 界  Queued\n\nOutput\nStarted\nWaiting\n\nArtifacts\nbuild.log\n\nNotes\nReview ✓\n\nFollow-up\nArchive the run"
  eq(reader:plain_text(), expected)
  local frame = app:frame(101, 28)
  local wide = plain(table.concat(frame, "\n"))
  -- Section headings carry the shared rule to the edge of their column.
  eq(wide:match("Steps ─[^\n]- Output ─") ~= nil, true)
  eq(wide:match("Artifacts ─[^\n]- Notes ─") ~= nil, true)
  eq(wide:match("Archive the run") ~= nil, true)
  local y, col
  for i, line in ipairs(frame) do
    local prefix = plain(line):match("^(.-)Review ✓")
    if prefix then y, col = i, ui.width(prefix) + 1 end
  end
  app:handle("click", y, col)
  app:handle("drag", y, col + 6)
  app:handle("release", y, col + 6)
  eq(reader:selected_text(), "Review")
  for _, width in ipairs({ 160, 96, 95, 40, 18, 1 }) do
    fits(reader, width, 28)
    eq(reader:selected_text(), "Review")
  end
  app:handle("document_start")
  local narrow = plain(table.concat(app:frame(40, 28), "\n"))
  eq(narrow:match("Set up +Passed") ~= nil, true, "A long step leaves short steps inline")
  eq(narrow:match("Test 界 +Queued") ~= nil, true)
  app:handle("select_all")
  eq(reader:selected_text(), expected)
  reader:set_content(ui.detail_document{ title = "Empty", sections = { { title = "Steps", fields = {} } } })
  eq(reader.value, "Empty")
  fits(reader, 120, 6)
  eq(reader:counter(), "1/1")
  local opened = 0
  reader:set_content(ui.detail_document{ columns = 2, sections = {
    { title = "Static", paragraphs = { "first\nsecond" } },
    { title = "Files", paragraphs = { "README" }, shortcut = "Alt+S",
      on_open = function() opened = opened + 1 end },
  } })
  for _, width in ipairs({ 120, 40 }) do
    local lines = app:frame(width, 12)
    for row, line in ipairs(lines) do
      local prefix = plain(line):match("^(.-)Files Alt%+S ↗")
      if prefix then app:handle("click", row, ui.width(prefix) + 1) end
    end
    app:handle("click", 1, 1)
    app:handle("select_all")
    eq(reader:selected_text(), "Static\nfirst\nsecond\n\nFiles\nREADME")
    app:handle("document_start")
  end
  eq(opened, 2, "Only the clickable heading opens, in either layout")
  reader:set_content(ui.detail_document{ columns = 2, lead = true, sections = {
    { title = "Status", paragraphs = { "Open" } },
    { title = "Notes", paragraphs = { "one\ntwo" } },
    { title = "Files", paragraphs = { "README" } },
  } })
  local lead = {}
  for _, line in ipairs(app:frame(120, 12)) do lead[#lead + 1] = plain(line) end
  eq(lead[1]:match("^Status") ~= nil and lead[1]:match("Notes") == nil, true, "A lead section takes its own rows")
  assert(lead[2]:match("^%s*$") and lead[3]:match("^Open"), "One blank row after the title")
  eq((lead[5]:match("^Notes.*Files")) ~= nil, true, "Later sections pair below it")
  assert(lead[6]:match("^%s*$") and lead[7]:match("^one.*README"))
  local help = ui.reader_shortcuts{ title = "Job", { "Ctrl+O", "Open job" } }
  eq(help.title, "Job")
  eq(help[1][1], "Ctrl+O")
  eq(help[#help][1], "Esc")
end
do
  -- Item rows and paragraphs share one plain-text buffer. An item can wrap
  -- across several display rows, move after a refresh or sit in column two.
  local opened, copied
  local name = "nested/long path/with 界 characters/notes.txt"
  local files = {
    { id = "one", label = "one.lua", value = "+1", icon = "L", on_open = function() opened = "one" end },
    { id = "two", label = name, value = "+2", icon = "N", on_open = function() opened = "two" end },
    { id = "three", label = "three", value = "Binary", icon = "", on_open = function() opened = "three" end },
  }
  local function content(heading, columns)
    return ui.detail_document{ columns = columns, sections = {
      { title = "Message", paragraphs = { heading } },
      { title = "Changed files", items = files, paragraphs = { "3 files changed" } },
    } }
  end
  local reader = ui.rich_text{ word_wrap = true, paragraphs = content("Test"),
    on_copy = function(_, text) copied = text return true end }
  local page = ui.app{ body = reader, focus = reader }
  local function find(text, w)
    for y, line in ipairs(page:frame(w, 30)) do
      local at = plain(line):find(text, 1, true)
      if at then return y, ui.width(plain(line):sub(1, at - 1)) + 1 end
    end
    error("Missing " .. text)
  end
  local y, x = find("+2", 21) -- value below the wrapped path
  eq(reader:current_item(), nil)
  local top = find("nested", 21)
  assert(top < y)
  page:handle("click", y, x)
  page:handle("release", y, x)
  eq(opened, nil)
  eq(reader:current_item().id, "two")
  local frame = page:frame(21, 30)
  for i = top, y do assert(frame[i]:find(ui.theme.selection, 1, true)) end
  assert(plain(frame[top]):find("❯ N nested", 1, true))
  page:handle("down")
  eq(reader:current_item().id, "three")
  page:handle("up")
  local short = plain(table.concat(reader:draw(21, 7, true), "\n"))
  assert(short:find("❯ N nested", 1, true) and short:find("+2", 1, true), short)
  reader:set_content(content("A new paragraph above\nwith another line", 2), true)
  page:frame(128, 30)
  eq(reader:current_item().id, "two", "Stable identities preserve the selection after relayout")
  page:handle("open")
  eq(opened, "two")
  y, x = find("one.lua", 128)
  page:handle("click", y, x)
  page:handle("drag", y, x + 3)
  page:handle("release", y, x + 3)
  page:handle("copy")
  eq(copied, "one")
  eq(opened, "two", "Drag does not open a list item")
  page:handle("select_all")
  page:handle("copy")
  eq(copied, "Message\nA new paragraph above\nwith another line\n\nChanged files\none.lua  +1\n"
    .. name .. "  +2\nthree  Binary\n3 files changed", "List decoration stays out of copied text")
  for _, width in ipairs({ 1, 5, 9, 21, 38, 96, 142 }) do fits(reader, width, 30) end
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
  eq(panel.notice.text, "Unavailable")
  eq(panel.notice.kind, "error")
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
  hints = { ui.move_hint, ui.actions_hint, ui.close_hint },
}
for _, notice in ipairs({ false, "Saved", "An error that takes more than one line" }) do
  foot.message = notice
  for _, w in ipairs({ 2, 3, 6, 8, 10, 18, 33, 80 }) do
    for _, h in ipairs({ 2, 6 }) do
      local frame = foot:frame(w, h)
      local first = plain(frame[foot.footer_offset + 1]):match("^%s*(⌃P)")
      eq(first, "⌃P")
      for _, line in pairs(frame) do assert(ui.width(plain(line)) <= w) end
    end
  end
end

-- Compact tab strips: the active label beside the others' icons, never
-- abbreviations; tabs without icons page with ‹ › arrows instead of letters.
do
  local iconic = ui.tabs{ items = { { label = "Progress", icon = "⊞", short = "Prog" }, { label = "History", icon = "↻", short = "Hist" },
    { label = "Timeline", icon = "◷" }, { label = "Notifications", icon = "✉", short = "Notif" }, { label = "Ready", icon = "○" } } }
  local line = plain(iconic:draw(46, 2)[1])
  eq(line:find("⊞ Progress", 1, true) ~= nil and not line:find("Hist", 1, true), true, "Active label with icons: " .. line)
  local paged = ui.tabs{ items = { "Overview", "Processes", "Ports", "CPU", "Memory", "Network", "Cycles", "Events", "Wall" } }
  line = plain(paged:draw(30, 2)[1])
  eq(line:match("^%s+Overview%s+›%s+1/9%s*$") ~= nil, true, "Pager: " .. line)
  eq(ui.width(line), 30)
  paged:handle("click", 1, paged.hits[2][1])
  eq(paged.index, 2, "The right arrow selects the next tab")
  line = plain(paged:draw(30, 2)[1])
  eq(line:match("‹%s+Processes%s+›%s+2/9") ~= nil, true, "Pager: " .. line)
  paged:handle("click", 1, paged.hits[1][1])
  eq(paged.index, 1, "The left arrow selects the previous tab")
  for w = 1, 30 do eq(ui.width(plain(paged:draw(w, 2)[1])) <= w, true, "Pager fits " .. w) end
end

-- A pane can choose its own inclusive phone cutoff, including when two
-- full tab labels would fit. A different app keeps the default breakpoint.
do
  local tabs = ui.tabs{ items = { "Files", "Git Log" }, compact = ui.compact, icons = false }
  local page = ui.app{ body = tabs, compact_max = 50 }
  local row = plain(page:frame(50, 5)[1])
  eq(page.size.name, "xs")
  eq(row:find("1/2", 1, true) ~= nil, true)
  page:handle("click", 1, tabs.hits[2][1])
  eq(tabs.index, 2)
  row = plain(page:frame(51, 5)[1])
  eq(page.size.name, "m")
  eq(ui.compact(), false)
  eq(row:find("Files", 1, true) ~= nil and row:find("Git Log", 1, true) ~= nil, true)
  eq(tabs.index, 2)
  ui.app{ body = ui.label{ text = "Other" } }:frame(51, 5)
  eq(ui.compact(), true, "The previous pane's compact limit does not leak")
end

-- The same measured columns drive rendering and hit testing across wraps and resizes.
do
  local finished = { "F7", "&Finished", "accent", checked = true, action = "toggle_finished" }
  local panel = ui.app{
    body = ui.label{ text = "Board" }, counter = "2/10", shortcuts = { { "Ctrl+P", "Actions" } }, close_hint = false,
    hints = { { "F10", "Build", priority = 1 }, finished, { "F2", "Save", priority = 1 }, { "Tab", "Views", priority = 1 },
      { "↵", "Open" }, { "/", "Filter", priority = 1 }, { "F3", "View" }, ui.refresh_hint },
    on_key = function(_, key)
      if key == "toggle_finished" then finished.checked = not finished.checked return true end
    end,
  }
  local function col(line, label)
    local at = assert(line:find(label, 1, true), line)
    return ui.width(line:sub(1, at - 1)) + 1
  end
  -- A narrow key shares the caption column with a wider key across the wrap.
  local hints = { ui.actions_hint, ui.close_hint, ui.refresh_hint, { "Enter", "Open" },
    { "Ctrl+G", "Properties" }, { "Ctrl+D", "Details", checked = false, action = "toggle_details" } }
  local hits = {}
  local legend = footer_lines(49, { hints = hints, order = { "Ctrl+P", "Esc", "Ctrl+R", "Enter", "Ctrl+G", "Ctrl+D" },
    wrap = true, hits = hits })
  eq(#legend, 2)
  local top, bottom = plain(legend[1]), plain(legend[2])
  for _, pair in ipairs{ { "Actions", "Open" }, { "Close", "Properties" }, { "Refresh", "Details" } } do
    eq(col(top, pair[1]), col(bottom, pair[2]), pair[2] .. " column")
  end
  eq(hits[4].first, col(bottom, "↵"))
  eq(hits[4].last, col(bottom, "Open") + 3)
  eq(hits[6].last, col(bottom, "Details") + 6)
  -- Short panes cap the footer at two rows, so use a tall one for three.
  local frame = panel:frame(46, 24)
  eq(panel.footer_offset, 21)
  local first, second, third = plain(frame[22]), plain(frame[23]), plain(frame[24])
  for _, labels in ipairs({ { "Actions", "Open", "Finished" }, { "Views", "Save", "Build" }, { "Filter", "View", "Refresh" } }) do
    eq(col(first, labels[1]), col(second, labels[2]))
    eq(col(second, labels[2]), col(third, labels[3]))
  end
  eq(third:sub(-4), "2/10")
  eq(panel:handle("click", 24, col(third, "Finished") + 7), true)
  eq(finished.checked, false)
  eq(panel:handle("release", 23, 1), false)
  eq(panel:handle("click", 23, col(second, "•")), false)
  eq(panel:handle("click", 24, 46), false)
  eq(finished.checked, false)
  frame = panel:frame(128, 12)
  eq(panel.footer_offset, 11)
  eq(panel:handle("click", 11, 1), false)
  eq(panel:handle("click", 12, col(plain(frame[12]), "F7")), true)
  eq(finished.checked, true)
  panel.message = "Updated"
  frame = panel:frame(46, 12)
  eq(panel:handle("click", 12, col(plain(frame[12]), "Finished")), true)
  eq(finished.checked, false)
  panel.message = nil
  frame = panel:frame(14, 12)
  eq(plain(frame[11]):find("F7 Finished", 1, true), 1)
  eq(plain(frame[12]):find("⌃R", 1, true), 1)
  eq(plain(frame[12]):sub(-4), "2/10")
  eq(panel:handle("click", 11, 1), true)
  eq(finished.checked, true)
  local empty_filter = ui.search_hints(panel.hints, true, true)
  eq(empty_filter[1][1], "Esc")
  eq(empty_filter[2], finished)
end

-- Readers advertise the actions they support, without needing explicit hints.
do
  local reader = ui.rich_text{ paragraphs = { "Read this" } }
  local page = ui.app{ body = reader, focus = reader, shortcuts = ui.reader_shortcuts{} }
  local function legend(width)
    local frame = page:frame(width, 12)
    return plain(table.concat(frame, "\n", page.footer_offset + 1))
  end
  eq(legend(80), "⌃P Actions • Esc Close")
  local count = 0
  page.on_refresh = function() count = count + 1 end
  eq(legend(80), "⌃P Actions • Esc Close • ⌃R Refresh")
  eq(legend(20), " ⌃P Actions\nEsc Close\n ⌃R Refresh")
  page:handle("click", 12, 5)
  eq(count, 1)
  page.hints = { ui.close_hint, ui.refresh_hint }
  eq(legend(80), "⌃P Actions • Esc Close • ⌃R Refresh")
  page.hints, page.keys = nil, { ["\18"] = "custom" }
  eq(legend(80), "⌃P Actions • Esc Close")
end

-- Refresh shares the footer rule. No layout, caret, or data work per animation step.
do
  local calls, layouts, reason = 0, 0
  local field = ui.field{ value = "Keep editing" }
  local panel = ui.app{
    body = field, hints = { ui.actions_hint, ui.close_hint }, counter = "3/7",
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
  for _, raw in ipairs({ "F1", "OP", "[11~", "[57364u" }) do eq(panel:binding(raw), "palette") end
  for _, raw in ipairs({ "OR", "[R", "[13~", "[57366u" }) do eq(panel:binding(raw), nil) end
  for _, raw in ipairs({ "\18", "[114;5u" }) do eq(panel:binding(raw), "refresh") end
  eq(panel:handle(panel:binding("[114;5u")), true)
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
  local pending = true
  panel.busy = function() return pending end
  local busy_frame = panel:frame(42, 8)
  local busy_start = assert(panel.pulse_start)
  panel:animate(busy_frame, busy_start + 2)
  for i = 1, 8 do
    if i ~= divider then eq(busy_frame[i], still[i]) end
  end
  eq(plain(busy_frame[divider]):find("━", 1, true) ~= nil, true)
  pending = false
  panel:animate(busy_frame, busy_start + 3)
  eq(busy_frame[divider], still[divider])
  eq(panel.pulse_start, nil)
  panel:refresh("auto")
  eq(reason, "auto")
  panel.refreshing = true
  panel:animate(frame, panel.pulse_start + 1.5)
  eq(plain(frame[divider]):find("━", 1, true) ~= nil, true)
  panel.refreshing = nil
  panel:frame(8, 2)
  eq(panel.divider_row, nil)
  panel:handle("palette")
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
      eq(ui.width(plain(ui.compose(ui.divider_row(phase), width, 1)[1])), width)
    end
  end
end

-- Mouse capture belongs to the pressed editor through release, including
-- across wrapped rows. No caret should be painted over the left margin.
do
  local note = ui.document { value = "Summer plans\nTravel by train\nTake the ferry" }
  local panel = ui.app { body = note, shortcuts = { { "Ctrl+P", "Actions" } } }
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
  panel:handle("palette")
  lines, row = panel:frame(32, 8)
  eq(row, 3, "The Actions prompt owns the caret")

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

-- Section headings, spacing and empty messages never participate in navigation.
do
  local opened
  local items = { "B1", "A1", "A2", "B2", "A3", "B3", "A4", "B4" }
  local groups = ui.grouped_list {
    groups = {
      { id = "A", title = "Alpha" },
      { id = "B", title = "Beta" },
      { id = "C", title = "Gamma", empty = "Nothing here" },
    },
    group_of = function(item) return item:sub(1, 1) end,
    items = items, icons = false,
    on_open = function(_, item) opened = item end,
  }
  eq(items[1], "B1")
  eq(groups:current(), "A1")
  eq(groups:counter(), "1/8")
  local lines = groups:draw(20, 13, true)
  eq(plain(lines[1]):match("%S+"), "Alpha")
  eq(plain(lines[6]):match("%S+"), "Beta")
  eq(plain(lines[13]):match("Nothing here"), "Nothing here")
  for _, y in ipairs({ 1, 2, 5, 6, 7, 10, 11, 12, 13 }) do eq(groups:handle("click", y, 3), false) end
  groups:handle("page_down")
  eq(groups:current(), "A3")
  groups:handle("down")
  groups:draw(20, 13, true)
  groups:handle("down")
  eq(groups:current(), "B1")
  groups:handle("wheel_down")
  eq(groups:current(), "B4")
  lines = groups:draw(20, 13, true)
  eq(plain(lines[3]):match("%S+"), "A3", "First group keeps its scroll position")
  eq(plain(lines[9]):match("❯ B4"), "❯ B4")
  groups:handle("click", 3, 4)
  eq(groups:current(), "A3")
  eq(opened, nil)
  groups:draw(20, 13, true)
  groups:handle("click", 3, 4)
  eq(opened, "A3")

  groups:filter("3")
  lines = groups:draw(20, 5, true)
  eq(#lines, 5)
  eq(groups:counter(), "1/2")
  eq(groups:handle("click", 3, 4), false)
  groups:handle("click", 5, 4)
  eq(groups:current(), "B3")
  groups:filter("b")
  eq(groups:counter(), "3/4")
  eq(groups:handle("click", 2, 4), false, "Discard stale click positions on filter changes")
  eq(plain(groups:draw(20, 2, true)[1]):match("%S+"), "Beta")
  groups:filter("absent")
  eq(plain(groups:draw(20, 1, true)[1]):match("No matches"), "No matches")
  eq(groups:handle("click", 1, 4), false)
  groups:filter("")
  groups:handle("last")
  for h = 0, 14 do
    fits(groups, 1, h)
    local frame = groups:draw(20, h, true)
    if h > 0 then eq(plain(table.concat(frame)):find("❯ B4", 1, true) ~= nil, true, "Selected row at height " .. h) end
  end
  groups:select(4)
  eq(plain(groups:draw(20, 1, true)[1]):match("❯ A4"), "❯ A4")
  groups:handle("down")
  eq(plain(groups:draw(20, 1, true)[1]):match("❯ B1"), "❯ B1")
  groups:handle("click", 1, 3)
  eq(groups:current(), "B1")
  groups:handle("open")
  eq(opened, "B1")
  groups:set_items({ "A1", "B2", "B1" })
  eq(groups:current(), "B1")
  eq(groups:counter(), "3/3")
end

do
  -- detail_end pulls a row's detail in next to its label; ⌃C can name what it copies.
  local function detail_row(w, label, stop)
    return plain(row_text(ui.list_row(w, { label = label, detail = "2.0 KiB", detail_end = stop }, false, true), w))
  end
  local row = detail_row(80, "notes.txt", 30)
  eq(ui.width(row), 80)
  eq(row:find("2.0 KiB", 1, true) + 6, 30, "the detail ends at detail_end")
  eq(detail_row(20, "a", 60):find("2.0 KiB", 1, true) + 6, 20,
    "detail_end never pushes past the row")
  local page = ui.app{ body = ui.label{ text = "file" }, copy_label = "Copy path", selection_value = function() return "path" end }
  eq(ui.palette_items(page)[1].label, "Copy path")
  page.copy_label = nil
  eq(ui.palette_items(page)[1].label, "Copy")
end
do
  -- Clicking either line of a record targets the same item.
  local input, opened = ui.field{ value = "keep" }, 0
  local function open() opened = opened + 1 end
  local list = ui.records{ items = { "first", "second" },
    render = function(item) return { { item }, { "continued" } } end, on_open = open }
  local page = ui.app{ body = ui.column{ input, list }, focus = input }
  page:frame(45, 14)
  local y = page.boxes[2].y
  page:handle("click", y + 3, 3)
  page:handle("release", y + 3, 3)
  eq(page.focus, list)
  eq(list:current(), "second")
  page:handle("click", y + 2, 4)
  page:handle("release", y + 2, 4)
  eq(opened, 1, "Double-click across two lines of the same record")
end
do
  -- An opt-in separator is drawn only between displayed records, with the next
  -- record, and it is neither selectable nor an orphan at a viewport edge.
  local list = ui.records{ items = { "a", "b", "c" }, whole_records = true,
    render = function(item) return { { item } } end,
    separator = function(item) if item == "b" then return { { "──", "faint" } } end end }
  local lines = list:draw(20, 4, true)
  eq(#lines, 4, "A rule takes one row between records")
  eq(plain(lines[3]):gsub("%s+$", ""), "  ──")
  eq(list:row_at(3, 4), nil, "The rule has no hit area")
  eq(list:row_at(4, 4), 3, "The record below the rule is clickable")
  eq(#list:draw(20, 3, true), 2, "The rule and the last record need two free rows")
  list:select(2)
  list:handle("down")
  eq(list:current(), "c", "Keyboard navigation skips the rule")
  lines = list:draw(20, 2, true)
  eq(#lines, 1, "A leading rule never displaces the selected record")
  eq(list:row_at(1, 4), 3)
end
do
  -- The same capture logic runs in scrolled lists, tables, records and trees.
  local items, opened = {}, 0
  for i = 1, 18 do items[i] = { id = i, label = "File " .. i } end
  local function open() opened = opened + 1 end
  local tree = ui.tree{ roots = items, multiple = true, range_select = true, format = function(v) return v end, on_open = open }
  for _, view in ipairs({ ui.list{ items = items, open_on_click = true, on_open = open },
      ui.table{ columns = { { key = "label", title = "File" } }, items = items, on_open = open },
      ui.records{ items = items, render = function(item) return { { item.label }, { "next" } } end, on_open = open },
      tree }) do
    local app = ui.app{ body = view, focus = view }
    view:select(16)
    app:frame(38, 9)
    local positions = {}
    for y = 1, 9 do
      local index = view:row_at(y, 12)
      if index and not positions[index] then positions[index] = y end
    end
    local a, b, c = assert(positions[14]), assert(positions[15]), assert(positions[16])
    app:handle("click", a, 12)
    eq(view.index, 14)
    app:handle("drag", c, 12)
    eq(view.index, 16)
    if view == tree then eq(#view:selected_items(), 3) end
    app:frame(38, 9)
    app:handle("drag", b, 12)
    app:handle("release", b, 12)
    eq(view.index, 15)
    if view == tree then eq(#view:selected_items(), 2) end
    app:handle("click", c, 12)
    app:handle("drag", a, 12)
    app:handle("release", a, 12)
    eq(view.index, 14)
    app:handle("drag", c, 12) -- No button held after release.
    eq(view.index, 14)
    eq(opened, 0)
  end
end
do
  -- Groups share rows in proportion to their size, and a group that cannot
  -- show every row says how many are out of view on its heading.
  local items = {}
  for i = 1, 12 do items[#items + 1] = "A" .. i end
  for i = 1, 3 do items[#items + 1] = "B" .. i end
  local g = ui.grouped_list{ groups = { { id = "A", title = "Alpha" }, { id = "B", title = "Beta" } },
    group_of = function(x) return x:sub(1, 1) end, items = items, icons = false }
  local lines = g:draw(30, 12, true)
  eq(plain(lines[1]):match("%+%d+ more"), "+6 more", "the larger group gets the larger share")
  eq(plain(lines[8]):match("(%S+)%s*$"), "A6")
  eq(plain(lines[10]):match("%+%d+ more"), "+2 more")
  eq(plain(lines[12]):match("(%S+)%s*$"), "B1")
  g:handle("last")
  lines = g:draw(30, 12, true)
  eq(plain(lines[10]):match("Beta"), "Beta", "moving the selection keeps the layout")
  eq(plain(lines[12]):match("❯ B3"), "❯ B3", "the window follows the selection")
  eq(plain(lines[10]):match("%+%d+ more"), "+2 more")
  eq(plain(g:draw(30, 20, true)[1]):match("more"), nil, "no cue when everything fits")
end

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
  eq(plain(ui.line(6, chart[1])), "   ▂██")
  eq(plain(ui.line(6, chart[2])), "  ▄███")
  eq(plain(ui.line(6, chart[3])), "·▆████")
  eq(plain(ui.line(3, ui.sparkbars({ 25 }, 3, 2, 100)[2])), "  ▄")
  local spaced = ui.sparkbars({ 25, 0, 50, 100 }, 8, 2, 100, { bar_width = 2, gap = 1 })
  eq(plain(ui.line(8, spaced[1])), "      ██")
  eq(plain(ui.line(8, spaced[2])), "·· ██ ██")
end
do
  local function spark(samples, width, ceiling)
    local spans = ui.sparkline(samples, width, ceiling)
    eq(ui.measure(spans), width)
    return plain(ui.line(width, spans))
  end
  eq(spark({}, 3), "   ")
  eq(spark({ 0, 25, 100, 150 }, 4, 100), "·▂██")
  eq(spark({ 200, 0, 1, 2 }, 3), "·▄█")
  eq(spark({ 0, 0 }, 3), " ··")
  eq(spark({ 8 }, 0), "")
end
do
  -- A column can fill its free cells with a glyph, on the side that align leaves free.
  local function column(span, width) return plain(ui.line(width or ui.measure({ span }), { span })) end
  eq(column({ "ab", "muted", width = 5, fill = "─" }), "ab───")
  eq(column({ "ab", width = 5, fill = "─", align = "right" }), "───ab")
  eq(column({ "ab", width = 5, fill = "·", align = "center" }), "·ab··")
  eq(column({ "", width = 5, fill = "漢" }), "漢漢 ")
  eq(column({ "abc", width = 2, fill = "─" }), "a…")
  eq(column({ "", width = 0, fill = "─" }, 2), "  ")
  eq(column({ "", width = -3, fill = "─" }, 2), "  ")
  eq(ui.span_text({ "ab", width = 4, fill = "." }), "ab..")
  eq(plain(ui.line(12, ui.gauge_spans(12, 0, { label = "漢字", label_width = 2, value = "" }))), "…  ▕       ▏",
    "A wide label that is cut keeps its column")
end
do
  local table_view = ui.table{
    items = { { name = "shell" } },
    columns = { { key = "name", format = function(value, item, width, selected)
      return { { "▾ ", "accent" }, { value, selected and "selected" or "text" } }
    end } },
  }
  local line = table_view:draw(24, 3, true)[2]
  eq(plain(line):sub(1, #"❯ ▾ shell"), "❯ ▾ shell")
  eq(line:find("\27[36;" .. ui.theme.selection .. "m", 1, true) ~= nil, true)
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
do
  local view = ui.table{
    items = { { id = 1, label = "界面" }, { id = 2, label = "longer than the cap" } },
    columns = {
      { key = "label", title = "Kind", min = 3, fit = 8, format = function(value) return { { "· ", "info" }, value } end },
      { key = "id", title = "Agent", min = 5 },
      { key = "id", title = "Host", min = 2, fit = 8, align = "right" },
    },
  }
  local rows = view:draw(40, 3, true)
  eq(table.concat(view.widths, ","), "8,24,4")
  eq(plain(rows[1]):sub(-4), "Host")
  eq(plain(rows[2]):sub(-1), "1")
  view:filter("界面")
  view:draw(50, 3, true)
  eq(table.concat(view.widths, ","), "6,36,4")
  view.columns[1].weight = 2
  view:draw(49, 3, true)
  eq(table.concat(view.widths, ","), "26,15,4")
  fits(view, 12, 3)
end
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
  -- A filter with no hits uses the same centred placement as any empty view.
  local missing = empty:draw(22, 15)
  local at
  for i, row in ipairs(missing) do if plain(row):find("No matches", 1, true) then at = i end end
  assert(at and at >= 6 and at <= 9, "the no-match title sits mid-body")
  assert(plain(missing[at + 1] or ""):find("Esc Clear filter", 1, true), "it names the next step")
  local shallow = ui.list{ items = {} }
  shallow:filter("zz")
  eq(plain(shallow:draw(30, 3)[1]):match("^%s*(.-)%s*$"):sub(1, 10), "No matches", "very shallow bodies use the first row")
end

local opened, reads = nil, 0
-- Folders are read between frames, so draw until every answer is there.
local function settle_files(pane)
  for _ = 1, 3 do pane:frame(60, 12) pane:poll_work() end
  pane:frame(60, 12)
end
local files = assert(ui.file_view {
  path = "/test",
  listing = { key = { "files fixture" }, fetch = function(_, path)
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
  end },
  on_open = function(_, entry) opened = entry.path end,
})
local files_pane = ui.app{ body = files }
settle_files(files_pane)
eq(files:current().name, "dir")
files:handle("right")
settle_files(files_pane)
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
settle_files(files_pane)
eq(files:current().path, opened)
eq(reads, 4)
files:handle("clear")
files:load("/bad")
settle_files(files_pane)
eq(files.message, "Cannot read directory: missing")
eq(files:directory(), "/test")
eq(ui.file_style { name = "script.LUA", file = true }.color, "blue")
eq(ui.file_style { name = "src" }.color, "accent")
ui.file_type("★", "danger", "abc")
eq(ui.file_style { name = "x.abc", file = true }.icon, "★")
do
  local title = "Update (.github/workflows/test.yml), 'src/主.lua:12' and README.md v2.3.1 (3/4) https://example.invalid/a.lua"
  local raw, paths = {}, {}
  for _, span in ipairs(ui.path_spans(title, "title", "info")) do
    raw[#raw + 1] = span[1]
    if span[2] == "info" then paths[#paths + 1] = span[1] else eq(span[2], "title") end
  end
  eq(table.concat(raw), title, "highlighted title keeps exact punctuation and spacing")
  eq(table.concat(paths, " "), ".github/workflows/test.yml src/主.lua README.md",
    "only file names and paths get highlighted")
end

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
  pane:handle("release", 3, 8)
  eq(opened, "/test/dir/foo bar.md")
  pane:handle("click", 2, 8)
  pane:handle("release", 2, 8)
  pane:handle("click", 2, 8)
  pane:handle("release", 2, 8)
  eq(files:counter(), "1/3", "double-click folds the directory")
end

-- Compare the actual terminal lines, including palette codes and selection background.
for _, icons in ipairs({ true, false }) do
  local directory = {
    { name = "match-dir" }, { name = ".match", file = true }, { name = "match.lua", file = true, symlink = true },
  }
  local tree = ui.file_view{ path = "/root", icons = icons,
    listing = { key = { "matches fixture", icons }, fetch = function()
      return { status = "ok", path = "/root", entries = directory }
    end },
    badge = function(entry) if entry.name == "match.lua" then return { "M", "warning" } end end }
  settle_files(ui.app{ body = tree })
  tree:filter("match")
  local deep = { name = "match.lua", label = "deeper/match.lua", path = "/root/deeper/match.lua", file = true }
  tree.source_search = { title = "Files", copy = function(entry) return entry.path end,
    run = function(_, _, _, done) done({ directory[1], directory[2], directory[3], deep }) end }
  local pane = ui.app{ body = tree, focus = tree, search = tree }
  pane:handle("text", "/")
  pane:poll_source(pane.source.due)
  for _, w in ipairs({ 4, 16, 80 }) do
    local normal = tree:draw(w, 6, true)
    local matches = pane.source.results:draw(w, 6, true)
    for i = 1, #directory do eq(matches[i], normal[i + 1], "Native Files row in source search") end
  end
  pane:frame(80, 12)
  eq(pane.source.results.index, 1)
  pane:handle("click", 5, 12)
  eq(pane.source:selection_value(), deep.path)
  local selected = pane.source.results:draw(80, 6, true)[4]
  eq(selected, row_text(ui.file_row(80, { entry = deep, matches = { { 8, 12 } } },
    { icons = icons, selected = true, badge = { "M", "warning" } }), 80))
  pane:handle("quit")
  eq(tree:current().name, "match-dir")
end

local status = ui.status { left = { { "Active", "success" } }, right = "3/4" }
eq(plain(status:draw(12)[1]), "Active   3/4")
do
  local segments = {
    { text = "main", icon = "" }, { text = "界面" }, { text = "src" }, { text = "init.lua" },
  }
  local bar = ui.status{ segments = segments, right = "3/4" }
  local row = bar:draw(48)[1]
  eq(plain(row):find("  main  界面  src  init.lua ", 1, true), 1)
  eq(plain(row):sub(-3), "3/4")
  -- The join takes the tab fill as ink and the selection fill (tier-dependent) as background.
  eq(row:find(ui.paint(ui.style{ fg = "bright_cyan" } .. ";" .. ui.theme.selection, ""), 1, true) ~= nil, true)
  ui.set_theme{ tab_background = { bg = 27 }, selection = { bg = "#010203" } }
  eq(bar:draw(48)[1]:find(ui.paint(ui.style{ fg = 27, bg = "#010203" }, ""), 1, true) ~= nil, true)
  ui.set_theme()
  for w = 0, 48 do fits(bar, w, 1) end
  bar.icons = false
  local fallback = plain(bar:draw(48)[1])
  eq(fallback:find(" main › 界面 › src › init.lua ", 1, true), 1)
  eq(plain(ui.statusline(5, { { text = "/long/name", tail = true } })), "…name")
  eq(plain(ui.statusline(4, { {}, { text = "x\27y" } })), "x?y")
  eq(plain(bar:draw(48, 1, false, 9)[1]):sub(-3), "3/4")
end
local viewer = ui.text_view { text = "short\nlong long long\nend" }
viewer:draw(10, 2)
viewer:handle("last")
eq(viewer.top, 3)
local progress = ui.progress { value = 0.675 }
eq(plain(ui.line(4, ui.progress_spans(4, 0.999))), "███▉")
eq(plain(ui.line(4, ui.progress_spans(4, 1))), "████")
eq(plain(ui.line(4, ui.progress_spans(4, 0))), ui.color_depth() <= 16 and "░░░░" or "────",
  "an empty progress bar keeps its track")
eq(plain(ui.progress{ value = 0.999 }:draw(12, 1)[1]), "██████▉  99%")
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
  local tagged = ui.tabs{ items = { "Work", "History" }, divider_badge = function() return { { "Host", "success" } } end }
  eq(plain(tagged:draw(22, 2)[2]), string.rep("─", 14) .. " Host ")
  ui.set_theme{ selection = { bg = "#123456" } }
  local badge = tagged:draw(22, 2)[2]
  eq(badge:find("\27[38;2;18;52;86m", 1, true) ~= nil, true)
  eq(badge:find("\27[48;2;18;52;86m ", 1, true) ~= nil, true)
  eq(badge:find("\27[38;2;18;52;86m", 1, true) ~= nil, true)
  ui.set_theme()
  eq(plain(tagged:draw(3, 2)[2]), "───")
  local route = ui.tabs{ items = { "History" }, divider_segments = { { text = "SSH" }, { text = "host" } } }
  local ruled = route:draw(22, 2)[2]
  eq(plain(ruled), string.rep("─", 8) .. " SSH  host ")
  eq(ruled:find(ui.paint(ui.style{ fg = "bright_cyan" }, ""), 1, true) ~= nil, true)
  eq(ruled:find(ui.paint(ui.selection.edge, ""), 1, true) ~= nil, true)
  local fallback = ui.rule{ icons = false, segments = { { text = "SSH", icon = "x" }, { text = "host" } } }
  eq(plain(fallback:draw(22, 1)[1]), string.rep("─", 8) .. "‹ SSH › host ›")
  for width = 0, 25 do fits(fallback, width, 1) end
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
  for _, available in ipairs({ 0, 1 }) do
    eq(pages:draw(39, 1, false, available)[1], string.rep(" ", available))
    eq(next(pages.hits), nil)
  end
  for w = 1, 65 do fits(pages, w, 1) end
  pages:handle("click", 1, pages.hits[2][1])
  eq(pages:current(), "Two")
  tabs.icons = false
  for _, w in ipairs({ 1, 5, 8, 12, 16, 46 }) do fits(tabs, w, 2) end

  local changes = 0
  local option = ui.checkbox{ label = "Merged", short = "M", shortcut = "F7", action = "merged",
    on_change = function() changes = changes + 1 end }
  local button = ui.button{ width = 5, label = "+", disabled = true }
  local options = ui.tabs{
    items = { "Files", "界面" }, index = 2,
    options = function(self) if self.index == 2 then return { option, button } end end,
  }
  local panel = ui.app{ body = options, option_strip = options, keys = { F7 = "merged" } }
  local line = plain(options:draw(64, 2)[1])
  eq(line:find("Merged", 1, true), nil)
  eq(#options.option_boxes, 1)
  eq(options.option_boxes[1].control, button)
  local bar = plain(panel:frame(64, 8)[8])
  local x = ui.width(bar:sub(1, assert(bar:find("F7 Merged", 1, true)) - 1)) + 1
  eq(panel:handle("click", 8, x + 3), true)
  eq(option.checked, true)
  eq(changes, 1)
  eq(options.index, 2)
  eq(panel:handle(panel:binding("[18~")), true)
  eq(option.checked, false)
  local limited = options:draw(64, 2, false, 36)
  eq(ui.width(plain(limited[1])), 36)
  eq(ui.width(plain(limited[2])), 64)
  for width = 0, 65 do fits(options, width, 2) end
  options:handle("tab")
  panel:frame(64, 8)
  eq(panel.footer_offset, 8)
  panel:handle("click", 8, x + 3)
  eq(changes, 2)
  eq(options:activate_option("merged"), false)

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
    shortcuts = { { "Enter", "Open" } }, hints = { ui.actions_hint, ui.move_hint, ui.close_hint },
  }
  local frame = panel:frame(80, 14)
  assert(plain(frame[14]):find("⌃P Actions • / Search • ↑↓ Move • Esc Close", 1, true))
  panel:handle("text", "/")
  panel:frame(80, 14)
  assert(panel.search_x and results.query == "", "Slash opens an empty local filter")
  panel:handle("quit")
  panel:frame(80, 14)
  assert(not panel.search_x and not panel.closed, "Esc dismisses the empty local filter")
  local wrapped = footer_lines(17, { hints = panel.hints, wrap = true, count_width = 3 })
  -- Narrow panes can use the third row to keep navigation visible.
  eq(#wrapped, 3)
  eq(plain(wrapped[1]), " ⌃P Actions")
  eq(plain(wrapped[2]), " ↑↓ Move")
  eq(plain(wrapped[3]), "Esc Close")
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
  -- Exercise the generated bootstrap and the actual viewer source without
  -- starting a terminal. The probe receives the same UI and args as the viewer.
  local function inspect_bundle(cmd, viewer_path)
    local args = {}
    for i, arg in ipairs(cmd) do
      assert(#arg < 131072, viewer_path .. " argument " .. i)
      if i >= 5 then
        assert(rex.json.decode(assert(rex.json.encode(arg))) == arg, "Argument split a UTF-8 character")
        local name, value = arg:match("^([^=]+)=(.*)$")
        assert(name, "Expected a Rex key=value argument")
        args[name] = value
      end
    end
    local host = { json = rex.json, exec = rex.exec, args = args }
    local env = setmetatable({ rex = host }, { __index = _G })
    env.loadstring = function(source, chunk)
      local compiled = setfenv(assert(loadstring(source, chunk)), env)
      if chunk == "@viewer.lua" then
        return function(toolkit) return toolkit, host.args, source end
      end
      return compiled
    end
    return env.loadstring(cmd[4], "@bootstrap")()
  end
  for _, viewer_path in ipairs({
    "plugins/files/browser.lua",
    "plugins/browser/viewer.lua",
    "plugins/notes/viewer.lua",
    "plugins/tasks/viewer.lua",
    "plugins/activity/viewer.lua",
    "lib/ui/demo.lua",
  }) do
    local options = { name = "sample", work_block = "work" }
    local cmd = ui.command(root .. "/" .. viewer_path, options, true)
    local toolkit, args, source = inspect_bundle(cmd, viewer_path)
    eq(args.name, "sample")
    eq(toolkit.style("accent"), ui.style("cyan"))
    eq(toolkit.timestamp("2024-02-29T23:30:00Z", { now = 1709253000 }), "1h ago")
    local child = toolkit.relaunch{ name = "child", text = ("界"):rep(24000) }
    local _, child_args, child_source = inspect_bundle(child, viewer_path)
    eq(child_source, source)
    eq(child_args.name, "child")
    eq(child_args.text, ("界"):rep(24000))
    eq(child_args.work_block, "work")
    eq(child_args.source_block, nil)
  end
end
do
  -- Icons belong to the renderer. Neither search nor the paste callback
  -- receives a decorated name, even for a custom label on a wrapper process.
  for _, set in ipairs{ "nerd", "unicode", "ascii" } do
    local old = ui.icon_set()
    ui.set_icons(set)
    local seen = {}
    for _, kind in ipairs{ "codex", "claude-code", "bash", "gemini-cli", "copilot", "crush", "aider",
        "pi", "vibe", "opencode", "unknown" } do
      local icon = ui.identity_glyph(kind)
      eq(ui.width(icon), 1)
      eq(seen[icon], nil)
      seen[icon] = true
      eq(ui.identity("Dev", kind), icon .. " Dev")
    end
    eq(ui.identity_glyph("-zsh"), ui.identity_glyph("bash"))
    ui.set_icons(old)
  end
  local reader = ui.rich_text{ paragraphs = {
    { "Owner ", ui.identity_span(ui.identity("Build", "codex")), " · ", ui.identity_span(ui.identity("Docs", "claude")) },
    "Raw " .. ui.glyph("shell") .. " text",
  } }
  for _, w in ipairs({ 9, 80 }) do
    reader:draw(w, 10, true)
    reader:handle("select_all")
    eq(reader:selected_text(), "Owner Build · Docs\nRaw " .. ui.glyph("shell") .. " text")
    eq(reader:plain_text(6, 6 + #ui.icon("codex")), "")
    eq(reader:plain_text(6, 6 + #ui.icon("codex") + 2), "Bu")
  end
  local targets, rows, chosen = {}, {}, nil
  for i = 1, 32 do
    rows[i] = "Source " .. i
    targets[i] = { id = ("block:%06d"):format(i), label = "Work " .. i,
      program = i == 1 and "codex" or i == 2 and "claude" or "fish" }
  end
  local list = ui.list{ items = rows }
  local owner = ui.app{ body = list, focus = list }
  list:select(30)
  owner:frame(36, 12)
  local top = list.top
  local function pick(items)
    ui.pick_work_pane(owner, items, function(item) chosen = item end)
    return owner.pages[1]
  end
  local popup = pick({ targets[1], targets[2] })
  for _, w in ipairs{ 25, 36, 132 } do
    local frame = owner:frame(w, 12)
    local text = plain(table.concat(frame, "\n"))
    assert(text:find("╭─ Paste into work pane", 1, true) or w == 25)
    assert(text:find(ui.identity("Work 1", "codex"), 1, true), text)
    assert(text:find(ui.identity("Work 2", "claude"), 1, true), text)
    eq(popup.height, 4)
    eq(popup.focus.bar, nil)
    for _, line in ipairs(frame) do eq(ui.width(plain(line)), w) end
  end
  owner:handle("quit")
  owner:frame(36, 12)
  eq(list.top, top)
  eq(list.index, 30)
  eq(chosen, nil)
  popup = pick(targets)
  owner:frame(36, 14)
  eq(popup.focus.bar.first, 1)
  owner:handle("last")
  owner:frame(36, 14)
  eq(popup.focus.bar.last, popup.focus.bar.height)
  owner:handle("insert", "Work 22")
  local frame = owner:frame(36, 14)
  eq(popup.focus.bar, nil)
  eq(popup.focus:current().label, "Work 22")
  for y, line in ipairs(frame) do
    local pos = plain(line):find(ui.identity("Work 22", "fish"), 1, true)
    if pos then
      local x = ui.width(plain(line):sub(1, pos - 1)) + 1
      owner:handle("click", y, x)
      eq(chosen, nil)
      owner:handle("release", y, x)
      break
    end
  end
  eq(chosen, targets[22])
  eq(chosen.label, "Work 22")
  eq(#owner.pages, 0)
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
        if method == "process" then return { foreground = { name = b.name, pid = 1 } } end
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
  eq(plain(view:frame(80, 8)[8]), "⌃P Actions • Esc Close")
  eq(ui.send_label(view, ui.send_target(host)), "Send to work pane")
  -- The run loop starts a copy, or a paste after a choice, in its next pass.
  local function act(key)
    view:handle(key)
    view:poll_work(os.clock())
  end
  local function press(raw) act(view:binding(raw)) end
  press("\3")
  eq(copied, value)
  eq(#sent, 0)
  eq(view.closed, nil)
  local clock, now = ui.notice_clock, 10
  ui.notice_clock = function() return now end
  press("[118;5u")
  eq(#sent, 0)
  eq(#view.pages[1].focus.items, 3)
  eq(view.pages[1].focus:current().id, "work")
  act("open")
  eq(view.notice.text, "Copied and pasted")
  eq(view.notice.kind, "success")
  now = 14
  eq(view:expire_notice(), false)
  now = 15
  eq(view:expire_notice(), true)
  eq(view.notice, nil)
  ui.notice_clock = clock
  eq(sent[1].id, "work")
  eq(sent[1].text, value)
  eq(focused, "work")
  view:handle("select_all")
  press("\22")
  eq(copied, "filter")
  act("open")
  eq(sent[2].text, "filter")
  view:handle("right")
  opener.window_id = "elsewhere"
  press("\22")
  eq(#sent, 2)
  eq(#view.pages[1].focus.items, 2)
  act("open")
  eq(focused, agent.block_id)
  shell.app, shell.name, shell.label = "claude-code", "node", "Reviewer"
  eq(ui.pane_program(host, shell), "claude")
  press("\22")
  local review = plain(table.concat(view:frame(70, 20), "\n"))
  assert(review:find(ui.identity("Reviewer", "claude"), 1, true) and review:find(ui.identity("assistant", "codex"), 1, true), review)
  view:handle("quit")
  eq(#sent, 3)
  shell.app, shell.name, shell.label = nil, "fish", "terminal"
  agent.app, agent.name = nil, "bash"
  eq(ui.send_label(view, ui.send_target(host)), "Send to work pane")
  press("\22")
  eq(#view.pages, 1)
  eq(#sent, 3)
  view:handle("text", "fish")
  eq(view.pages[1].focus:current().id, "terminal")
  eq(view.pages[1].focus:counter(), "1/1")
  view:handle("quit") -- Clear the chooser filter before dismissing it.
  eq(#view.pages, 1)
  view:handle("quit")
  eq(view.notice.text, "Copied, nothing sent")
  eq(#sent, 3)
  press("\22")
  view:handle("down")
  shell.window_id = "elsewhere"
  act("open")
  eq(#view.pages, 0)
  eq(#sent, 3)
  eq(view.notice.text, "Work pane no longer available")
  shell.window_id = "tab"
  press("\22")
  view:handle("down")
  act("open")
  eq(focused, shell.block_id)
  eq(#sent, 4)
  shell.placement = "detached"
  eq(ui.send_label(view, ui.send_target(host)), "Send to " .. ui.icon("shell") .. "assistant")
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
  eq(view.notice.text, "Copied · No work pane in this tab")
  eq(copied, value)
  value = nil
  press("\3")
  eq(view.edit_notice, "Nothing selected")
  eq(copied, "copy only")
end

do
  local requests, opened, copied = {}, nil, nil
  local host = { exec = function(_, opts) copied = opts.stdin return { ok = true } end }
  local original = ui.list{ items = { "first", "second" } }
  original:select(2)
  original.source_search = {
    title = "Repository", label = function(item) return item.title end,
    copy = function(item) return item.path end, open = function(item) opened = item.id end,
    run = function(_, query, cursor, done)
      requests[#requests + 1] = { query, cursor }
      if query == "fail" then return done(nil, "Read failed") end
      if cursor then return done({ { id = 2, title = "Two", path = "/two" } }) end
      return done({ { id = 1, title = "One", path = "/one" } }, nil, "next")
    end,
  }
  local app = ui.app{ body = original, focus = original, search = original, host = host, shortcuts = {} }
  app:handle("insert", "/")
  eq(original.query, "/")
  eq(#app.pages, 0)
  app:handle("clear")
  original:select(2)
  app:handle("text", "/")
  local source = assert(app.source)
  function app:on_key(key)
    assert(key ~= "backspace" and key ~= "delete", "Source edits must stay in the query field")
  end
  app:handle("backspace")
  app:handle("delete")
  eq(#app.pages, 0)
  for _, width in ipairs({ 12, 32, 90 }) do
    local lines, row, col = app:frame(width, 10)
    eq(ui.width(plain(lines[1])), width)
    for _, line in ipairs(lines) do eq(ui.width(plain(line)) <= width, true) end
    eq(row, 1)
    eq(col >= app.search_x, true)
    eq(plain(table.concat(lines)):find("second", 1, true) ~= nil, true)
  end
  app:handle("text", "sub")
  app:handle("text", "/path")
  app:handle("open")
  app:poll_source(source.due - 0.01)
  eq(#requests, 0)
  app:poll_source(source.due)
  eq(#requests, 1)
  eq(requests[1][1], "sub/path")
  app:frame(90, 10)
  app:handle("down")
  app:handle("open")
  eq(requests[2][2], "next")
  eq(source:current().id, 2)
  app:handle("copy")
  app:poll_work(os.clock())
  eq(copied, "/two")
  app:frame(90, 10)
  app:handle("click", 2, 3)
  app:handle("release", 2, 3)
  app:handle("click", 2, 3)
  app:handle("release", 2, 3)
  eq(opened, 1)
  app:handle("select_all")
  app:handle("insert", "fail")
  eq(source:current(), nil)
  app:poll_source(source.due)
  eq(source.message, "Read failed")
  app:handle("refresh")
  eq(#requests, 4)
  app:handle("quit")
  eq(app.source, nil)
  eq(original:current(), "second")
  eq(original.query, "")
  app:handle("text", "missing")
  app:handle("text", "/")
  eq(app.source.field.value, "missing")
  app:poll_source(app.source.due)
  eq(requests[5][1], "missing")
  app:handle("text", "/")
  eq(app.source.field.value, "missing/")
  app:handle("clear")
  eq(app.source.display, false)
  app:handle("quit")
  eq(original.query, "missing", "Restore the original filter when leaving source search")
end

do
  local jobs = {}
  local host = { exec = { start = function()
    local job = { running = function(self) return not self.finished end,
      kill = function(self) self.killed = true end,
      wait = function(self) assert(not self.killed) return self.result end }
    jobs[#jobs + 1] = job
    return job
  end } }
  local list = ui.list{ items = { "loaded" } }
  list.source_search = {
    title = "History", label = function(row) return row.id end, open = function() end,
    run = function(page, query, _, done)
      page:read_async({ "history", query }, {}, function(result) return done({ result }) end, true)
    end,
  }
  local app = ui.app{ body = list, search = list, host = host }
  app:handle("text", "/")
  local source = app.source
  app:handle("text", "a")
  app:poll_source(source.due)
  local stale = source.pending_read.done
  app:handle("text", "b")
  eq(jobs[1].killed, true)
  app:handle("backspace")
  app:poll_source(source.due)
  stale({ id = "obsolete" })
  eq(source:current(), nil)
  jobs[2].result, jobs[2].finished = { id = "a" }, true
  app:poll_source(0)
  eq(source:selection_value(), "a")
  app:handle("refresh")
  app:handle("tab")
  eq(jobs[3].killed, true)
  eq(app.source, nil)
  app:handle("text", "/")
  app:handle("text", "exit")
  app:poll_source(app.source.due)
  app:handle("quit")
  eq(jobs[4].killed, true)
  eq(#app.pages, 0)
end

-- Charts: chips, chip grids, braille plots and cards.
do
  eq(ui.chip_ink("green"), "black")
  eq(ui.chip_ink("red"), "bright_white")
  eq(ui.chip_ink("bright_black"), "bright_white")
  local pill = ui.chip("42", "green", 5)
  eq(ui.measure(pill), 5)
  eq(plain(ui.line(5, pill)), "▐42 ▌")
  eq(plain(ui.line(1, ui.chip("x", "red", 1))), "█")
  eq(#ui.chip("x", "red", 0), 0)
  eq(plain(ui.line(6, ui.chip("toolong", "red", 6))), "▐too…▌")
  local cells = ui.proportion({ 1, 1, 2 }, 4)
  eq(table.concat(cells, ","), "1,2,3,3")
  eq(table.concat(ui.proportion({ 0, 0 }, 2), ","), "2,2")
  eq(plain(ui.line(20, ui.legend({ { "app", "red" }, { "free", "bright_black" } }))), "■ app  ■ free       ")

  local grid = ui.chip_grid{ chips = { { label = "1", fill = "red" }, { label = "2", fill = "green" }, { label = "3", fill = "cyan" } }, columns = 2 }
  for _, size in ipairs({ { 1, 1 }, { 3, 2 }, { 9, 2 }, { 20, 5 } }) do fits(grid, size[1], size[2]) end
  local rows = grid:draw(9, 4)
  eq(plain(rows[1]), "         ")
  eq(plain(rows[2]), "▐1 ▌ ▐2 ▌")
  eq(plain(rows[3]), "▐3 ▌     ")
  local fixed = ui.chip_grid{ chip_width = 4, center = false, chips = { { label = "9", fill = "red" } } }
  eq(plain(fixed:draw(14, 1)[1]), "▐9 ▌          ")
  eq(#ui.chip_grid{ chips = {} }:draw(5, 3), 3)

  local chart = ui.plot{ series = { { values = { 0, 1, 2, 3 }, style = "red", fill = true } }, ceiling = 3 }
  for _, size in ipairs({ { 1, 1 }, { 2, 1 }, { 8, 3 }, { 30, 10 } }) do fits(chart, size[1], size[2]) end
  local drawn = chart:draw(2, 1)
  eq(plain(drawn[1]), "⣠⣾")
  eq(plain(ui.plot{ series = { { values = {} } } }:draw(3, 1)[1]), "   ")
  eq(plain(ui.plot{ series = { { values = { 0 / 0, 1 } } } }:draw(1, 1)[1]), "⠈")
  -- Newest samples sit at the right edge and older ones scroll off the left.
  eq(plain(ui.plot{ series = { { values = { 9, 9, 9, 0, 0 } } }, ceiling = 9 }:draw(1, 1)[1]), "⣀")
  assert(chart:draw(2, 3)[3]:find("\27%[2;31m"), "Filled areas use a dim version of the series style")

  local pressed = 0
  local card = ui.card{ title = "CPU  42%", right = { { "live", "muted" } }, on_press = function() pressed = pressed + 1 end,
    body = ui.column{ chart, ui.label{ text = "load 1.0", height = 1 } } }
  for _, w in ipairs({ 1, 3, 5, 6, 8, 12, 20, 40 }) do
    for _, h in ipairs({ 1, 2, 3, 5, 9 }) do fits(card, w, h) end
  end
  local box = card:draw(24, 5, false)
  eq(plain(box[1]), "╭─ CPU  42% ──── live ─╮")
  eq(plain(box[4]), "│ load 1.0             │")
  eq(plain(box[5]), "╰──────────────────────╯")
  eq(plain(card:draw(14, 3, false)[1]), "╭─ CPU  42% ─╮")
  assert(card:draw(24, 5, true)[1]:find(ui.theme.border_focus, 1, true), "A focused card highlights its border")
  assert(card:draw(24, 5, false)[1]:find(ui.theme.border, 1, true), "Cards use the border role")
  assert(card.focusable and card:handle("click") and card:handle("open"))
  eq(pressed, 2)
  assert(not ui.card{ title = "x", body = ui.label{ text = "" } }.focusable, "Cards without an action stay out of focus order")
  eq(#ui.compose(ui.column{ ui.label{ text = "a" } }, 0, 2), 2)
end

-- Data visualisation: eighth-block meters, gauges, ramped and braille sparklines.
do
  local function units(spans)
    local text, n = plain(ui.line(ui.measure(spans), spans)), 0
    for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
      if ch == "█" then n = n + 8 else
        for i, e in ipairs({ "▏", "▎", "▍", "▌", "▋", "▊", "▉" }) do if ch == e then n = n + i end end
      end
    end
    return n
  end
  for w = 1, 10 do
    eq(ui.measure(ui.meter_spans(w, 0)), w, "meter width at 0")
    eq(units(ui.meter_spans(w, 0)), 0, "empty meter")
    eq(ui.measure(ui.meter_spans(w, 1 / 16)), w, "meter width at 1/16")
    eq(units(ui.meter_spans(w, 1 / 16)), math.max(1, math.floor(w / 2 + 0.5)), "meter at 1/16, width " .. w)
    eq(ui.measure(ui.meter_spans(w, 0.5)), w, "meter width at 1/2")
    eq(units(ui.meter_spans(w, 0.5)), w * 4, "meter at 1/2, width " .. w)
    eq(units(ui.meter_spans(w, 1)), w * 8, "full meter")
    eq(units(ui.meter_spans(w, 0.999)), w * 8 - 1, "an unfinished meter keeps its last eighth open")
  end
  eq(#ui.meter_spans(0, 0.5), 0)
  eq(units(ui.meter_spans(4, 0 / 0)), 0, "NaN draws an empty meter")
  eq(plain(ui.line(10, ui.meter_spans(10, 0.5))), "█████─────")
  eq(plain(ui.line(4, ui.meter_spans(4, 0.25, { track = false }))), "█   ")
  -- A percentage inside the bar keeps the width and splits its colours at the fill.
  local function inside(w, f, opts)
    opts = opts or {}
    opts.percent, opts.done = "inside", "success"
    local spans = ui.meter_spans(w, f, opts)
    eq(ui.measure(spans), w, "inside meter width " .. w)
    return plain(ui.line(w, spans)), spans
  end
  for _, case in ipairs({ { 12, 0, "░░░░░0%░░░░░" }, { 12, 0.5, "████50%░░░░░" }, { 12, 1, "████100%████" },
    { 8, 0.25, "██25%░░░" }, { 6, 0.5, "█50%░░" }, { 6, 1, "█100%█" }, { 5, 0, "░0%░░" }, { 4, 0.5, "██░░" },
    { 12, 0.999, "████99%████▉" }, { 12, 0.001, "▏░░░░1%░░░░░" }, { 12, 0 / 0, "░░░░░0%░░░░░" },
    { 100, 0.29, string.rep("█", 29) .. string.rep("░", 19) .. "29%" .. string.rep("░", 49) } }) do
    eq((inside(case[1], case[2])), case[3], case[1] .. " cells at " .. case[2])
  end
  for w = 1, 12 do for step = 0, 20 do inside(w, step / 20) end end
  local filled = ui.style("accent") .. ";7"
  local _, spans = inside(12, 0.5)
  eq(spans[2][1] .. "|" .. spans[2][2] .. "|" .. spans[3][1] .. "|" .. spans[3][2], "50|" .. filled .. "|%|text",
    "Digits over the fill take the bar colour as background")
  local _, full_bar = inside(12, 1)
  eq(full_bar[2][2], ui.style("success") .. ";7", "A full bar uses its done colour")
  eq((inside(12, 0, { track = false })), "     0%     ")
  assert(ui.line(12, spans, { background = "selection" }):find(filled .. "m50", 1, true),
    "A selected row keeps the fill behind its digits")
  local meter = ui.meter{ value = 46 / 47, percent = "inside", animate = false }
  eq(plain(meter:draw(12, 1)[1]), "████98%████▊", "Round to the nearest percent and label the bar once")
  meter.percent = true
  eq(plain(meter:draw(12, 1)[1]), "██████▉  98%", "An outside label keeps its own column")
  eq(ui.ramp_style(0), "chart_1")
  eq(ui.ramp_style(0.5), "chart_3")
  eq(ui.ramp_style(1), "chart_4")
  assert(ui.line(4, ui.meter_spans(4, 0.9, { ramp = true })):find(ui.theme.chart_4, 1, true), "ramp colours high values")
  assert(ui.line(4, ui.meter_spans(4, 1, { done = "success" })):find(ui.theme.success, 1, true), "done styles a full bar")
  local saved = ui.color_depth()
  ui.set_color_depth(16)
  eq(plain(ui.line(4, ui.meter_spans(4, 0))), "░░░░", "16-colour terminals shade the track")
  ui.set_color_depth(saved)

  eq(plain(ui.line(30, ui.gauge_spans(30, 0.42, { label = "CPU" }))), "CPU ▕████████▍           ▏ 42%")
  for w = 1, 40 do eq(ui.measure(ui.gauge_spans(w, 0.42, { label = "Memory", value = "3.2 GB" })) <= w, true, "gauge fits " .. w) end
  eq(plain(ui.line(10, ui.gauge_spans(10, 0.42, { label = "CPU" }))), "CPU ▉─ 42%")
  local gauge = ui.gauge{ label = "CPU", value = function() return 0.5 end, ramp = true }
  local meter = ui.meter{ value = 0.3, percent = true }
  for _, size in ipairs({ { 1, 1 }, { 5, 1 }, { 12, 2 }, { 46, 1 }, { 90, 3 } }) do fits(gauge, size[1], size[2]); fits(meter, size[1], size[2]) end
  eq(plain(meter:draw(20, 1)[1]), "████▌──────────  30%")

  eq(plain(ui.line(6, ui.spark_spans({ 0, 1, 2, 4 }, 6))), "  ·▂▄█")
  eq(ui.measure(ui.spark_spans({ 1, 2, 3, 4, 5, 6, 7, 8 }, 3)), 3, "sparklines drop old samples instead of overflowing")
  eq(plain(ui.line(3, ui.spark_spans({ 9, 1, 2 }, 2, { ceiling = 2 }))), "▄█ ")
  assert(ui.line(2, ui.spark_spans({ 1, 10 }, 2, { ramp = true })):find(ui.theme.chart_4, 1, true))
  eq(ui.measure(ui.braille_spark({ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9 }, 3)), 3)
  eq(plain(ui.line(2, ui.braille_spark({ 0, 3 }, 2, { ceiling = 3 }))), " ⣸", "the rise connects to the previous sample")
  eq(plain(ui.line(2, ui.braille_spark({}, 2))), "  ")
end

do
  -- Breakpoints and the master-detail split.
  eq((ui.breakpoint(46, 40)), "xs")
  eq((ui.breakpoint(90, 28)), "m")
  eq((ui.breakpoint(120, 28)), "l")
  eq((ui.breakpoint(220, 50)), "xl")
  local _, short = ui.breakpoint(160, 14)
  local _, _, tall = ui.breakpoint(180, 48)
  eq(short, true)
  eq(tall, true)
  local items = {}
  for i = 1, 30 do items[i] = { id = "f" .. i, label = "file " .. i } end
  local master = ui.list{ items = items, format = function(item) return { label = item.label } end }
  local shown = {}
  local detail = ui.text_view{ text = function() return shown[#shown] and shown[#shown].label or "" end }
  local split = ui.split{ master = master, detail = detail,
    on_select = function(_, item) shown[#shown + 1] = item end }
  local page = ui.app{ body = split, focus = master, hints = { ui.close_hint } }
  local function box_of(node)
    for _, box in ipairs(page.boxes) do if box.node == node then return box end end
  end
  for _, case in ipairs({ { 46, 40, "below" }, { 90, 28, "below" }, { 120, 28, "side" }, { 180, 48, "side" },
    { 220, 50, "side" }, { 160, 14, "side" }, { 90, 10, "hidden" } }) do
    local w, h, mode = case[1], case[2], case[3]
    local frame = page:frame(w, h)
    eq(split.mode, mode, w .. "x" .. h)
    eq(#frame, h)
    for i, line in ipairs(frame) do
      local cells = ui.width(plain(line))
      assert(cells == w or (i > (page.footer_offset or h) - 1 and cells <= w), w .. "x" .. h .. " row " .. i)
    end
    local m, d = box_of(master), box_of(detail)
    if mode == "side" then
      eq(m.y, d.y)
      eq(d.x, m.x + m.w + 2, "a rule and a gutter cell separate the panes")
      assert(m.w >= 40 and d.w >= 30)
      eq(m.w, math.max(40, math.floor((w - 2) * 0.42)))
      assert(plain(frame[m.y]):sub(m.w + 1):find("│", 1, true), "vertical rule")
    elseif mode == "below" then
      eq(m.x, d.x)
      eq(d.y, m.y + m.h + 1)
      eq(m.w, w)
    else
      eq(d, nil, "hidden detail takes no space")
      eq(m.h > 0, true)
    end
  end
  eq(page.size.name, "m")
  eq(page.size:at_least("m"), true)
  eq(page.size:at_least("l"), false)
  eq(shown[1].id, "f1", "the first selection shows at once")
  page:frame(180, 48)
  page:handle("down")
  page:frame(180, 48)
  page:handle("down")
  page:frame(180, 48)
  eq(#shown, 1, "the detail waits while the selection moves")
  assert(page:animating(), "the pending update keeps frames running")
  local clock = os.clock()
  page:animate(page:frame(180, 48), clock + 0.05)
  eq(#shown, 1)
  page:animate(page:frame(180, 48), clock + 0.5)
  eq(#shown, 2)
  eq(shown[2].id, "f3", "only the resting selection shows")
  eq(split.shown_key, "f3", "the timer records the final key, not the first key in the burst")
  page:frame(180, 48)
  eq(split.due, nil, "no duplicate timer for the same selection")
  page:handle("down")
  page:frame(180, 48)
  page:handle("up")
  page:animate(page:frame(180, 48), os.clock() + 1)
  eq(#shown, 2, "returning to the same selection cancels the pending change")
  page:handle("down")
  page:frame(180, 48)
  page:animate(page:frame(90, 10), os.clock() + 1)
  eq(#shown, 2, "hiding the detail cancels its pending change")
  -- Tab moves focus between the panes when the detail can take it.
  local editor = ui.list{ items = { "a" } }
  local split2 = ui.split{ master = ui.list{ items = { "x", "y" } }, detail = editor }
  local page2 = ui.app{ body = split2 }
  page2:frame(180, 30)
  local first = page2.focus
  page2:handle("tab")
  eq(page2.focus, editor)
  page2:handle("tab")
  eq(page2.focus, first)
  -- A hidden collapse drops the detail below the breakpoint.
  local split3 = ui.split{ master = ui.list{ items = { "x" } }, detail = ui.label{ text = "d" }, collapse = "hidden" }
  local page3 = ui.app{ body = split3 }
  page3:frame(90, 28)
  eq(split3.mode, "hidden")
  page3:frame(140, 28)
  eq(split3.mode, "side")
end
do
  -- Empty states name the next step; a filter with no hits names the query.
  local state = ui.empty_state({ title = "No tasks", key = "F2", hint = "Add a task" }, "")
  eq(state.title, "No tasks")
  eq(#state.actions, 1)
  state = ui.empty_state("No tasks", "x  y")
  eq(state.title, "No matches for “x y”")
  eq(state.actions[1][1], "Esc")
  state = ui.empty_state(function(_, q) return { title = "Open " .. q, key = "↵", hint = "Open" } end, "3000")
  eq(state.title, "Open 3000")
  eq(#state.actions, 2, "a custom filtered state still offers Esc")
  local list = ui.list{ items = { "alpha" }, empty = { title = "No items", key = "F2", hint = "Add one" } }
  list:set_items({})
  local lines = list:draw(30, 4, false)
  eq(plain(lines[1]), "No items" .. string.rep(" ", 22))
  eq(plain(lines[2]), "F2 Add one" .. string.rep(" ", 20))
  local centered = ui.list{ items = {}, center_empty = true }
  centered:filter("zzz")
  local rows = {}
  for i, row in ipairs(centered:draw(40, 6, false)) do rows[i] = plain(row) end
  local text = table.concat(rows, "\n")
  assert(text:find("No matches for “zzz”", 1, true), text)
  assert(text:find("Esc Clear filter", 1, true), text)
  for _, w in ipairs({ 4, 12, 26, 60 }) do fits(centered, w, 6) fits(list, w, 3) end
  local spans, used = ui.empty_actions({ { "↵", "Open localhost:3000" }, { "Esc", "Clear filter" } }, 24)
  eq(used, 21, "actions that don't fit are left off")
  eq(#spans, 2)
end
do
  -- Action feedback: kinds, expiry, footer height, error dismissal and undo.
  local clock = 100
  local saved_clock = ui.notice_clock
  ui.notice_clock = function() return clock end
  local list = ui.list{ items = { "a", "b", "c", "d", "e", "f" } }
  local hints = {}
  for i = 1, 9 do hints[i] = { "F" .. (i + 1), "Action" .. i, "accent" } end
  local page = ui.app{ body = list, focus = list, hints = hints, shortcuts = { { "Ctrl+P", "Actions" } } }
  local function footer(w, h)
    local frame = page:frame(w, h)
    local rows = {}
    for i = 1, #frame do rows[i] = plain(frame[i]) end
    return rows
  end
  local before = footer(46, 12)
  local undone = 0
  page:notify("Copied install.sh", { kind = "success",
    action = { key = "Ctrl+Z", label = "Undo", run = function() undone = undone + 1 end } })
  local after = footer(46, 12)
  eq(#after, #before, "notice keeps the frame height")
  local divider = page.divider_row
  assert(after[divider]:find("✓ Copied install.sh · ⌃Z Undo", 1, true), after[divider])
  assert(after[divider]:find("─", 1, true), "the notice rides on the divider")
  for i = divider + 1, 12 do eq(after[i], before[i], "footer row " .. i .. " is unchanged") end
  assert(page:frame(46, 12)[divider]:find(ui.theme.success, 1, true), "success notices use the success role")
  -- Too short for a divider: the notice borrows the last footer row instead.
  local short = page:frame(46, 3)
  assert(plain(short[#short]):find("Copied", 1, true), "short panes still show the notice")
  for w = 8, 50, 7 do for _, row in ipairs(page:frame(w, 6)) do assert(ui.width(plain(row)) <= w) end end
  eq(page:binding("\26"), "notice_action")
  eq(page:binding("[122;5u"), "notice_action")
  assert(page:handle("notice_action"))
  eq(undone, 1)
  eq(page.notice, nil, "the action dismisses its notice")
  eq(page:binding("\26"), nil)
  page:notify("Saved", "success")
  eq(page:expire_notice(0), false)
  clock = 104
  eq(page:expire_notice(0), true, "success notices expire after four seconds")
  eq(page.notice, nil)
  page:notify("Cannot copy · ⌃R to retry", "error")
  clock = 1000
  eq(page:expire_notice(0), false, "errors stay until the next key")
  assert(footer(46, 12)[page.divider_row]:find("✗ Cannot copy", 1, true))
  page:handle("down")
  eq(page.notice, nil, "the next key dismisses an error")
  page:notify("Saved", "success")
  page:handle("release")
  eq(page.notice ~= nil, true, "a mouse release keeps the notice")
  page:handle("down")
  eq(page.notice, nil, "the next key dismisses any notice")
  page:notify("Copying 3 files", { kind = "progress" })
  page:handle("down")
  eq(page.notice ~= nil, true, "progress survives keys")
  eq(page.notice_moving, true)
  page:expire_notice(0)
  local first = footer(46, 12)[page.divider_row]
  eq(page:expire_notice(0.15), true, "the progress spinner advances")
  assert(footer(46, 12)[page.divider_row] ~= first)
  page:notify("Copied 3 files", "success")
  eq(page.notice_moving, false, "a replacement ends the progress state")
  page:notify(nil)
  eq(page.notice, nil)
  eq(page.notice_moving, nil)
  ui.notice_clock = saved_clock
end

do
  eq(ui.padded_icon("time", "nerd"), ui.glyph("time", "nerd") .. "  ")
  eq(ui.padded_icon("key", "ascii"), "K ")
  eq(ui.padded_icon("subscription", "unicode"), "▤ ")
  local rule = ui.rule{ left = function(width) return { width >= 12 and "Full summary" or "Summary" } end,
    badge = { "Local" } }
  local wide = plain(rule:draw(35, 1)[1])
  assert(wide:match("^Full summary ") and wide:find("Local", 1, true))
  eq(plain(rule:draw(8, 1)[1]), "Summary ")
  for _, width in ipairs({ 1, 3, 4, 5, 8, 17, 30 }) do fits(rule, width, 1) end

  local hit
  local bars = ui.bar_chart{ values = { 0, 50, 100 }, gap = 1, style = function(i) return i == 2 and "danger" end,
    labels = function(i) return ({ "A", "B", "C" })[i] end, on_sample = function(i) hit = i end }
  local lines, boxes = ui.compose(ui.card{ title = "Chart", body = bars }, 15, 5)
  eq(plain(lines[3]), "│ ··· ███ ███ │")
  eq(plain(lines[4]), "│  A   B   C  │")
  eq(ui.chart_click(boxes, 3, 7), true)
  eq(hit, 2)
  eq(ui.chart_click(boxes, 3, 6), false, "The space between bars has no value")
  eq(ui.chart_click(boxes, 1, 7), false)
  for _, w in ipairs({ 1, 2, 5, 7, 26, 100 }) do fits(bars, w, 3) end
  local values = { 1, 7, 3, 5 }
  local plot = ui.plot{ series = { { values = values } }, stretch = true, on_sample = function(i) hit = i end }
  lines, boxes = ui.compose(plot, 70, 2)
  eq(ui.chart_click(boxes, 2, 1), true)
  eq(hit, 1)
  eq(ui.chart_click(boxes, 1, 70), true)
  eq(hit, 4)
  plot.series = {}
  lines, boxes = ui.compose(plot, 40, 2)
  eq(ui.chart_click(boxes, 1, 20), false)

  local pos, height
  local wrapped = ui.text_view{ word_wrap = true, text = { { "one two three\nfour", "accent" }, "", "six" } }
  fits(wrapped, 9, 6)
  eq(table.concat(wrapped.lines, "|"), "one two|three|four||six")
  eq(wrapped.styles[3], "accent")
  eq(wrapped.styles[4], nil)
  local view = ui.text_view{ text = "report", scrollbar = true, render = function(_, w, h)
    height = h
    local rows = {}
    for i = 1, 12 do rows[i] = ui.line(w, { tostring(i) }) end
    return rows, function(y, x) pos = { y, x } return true end
  end }
  fits(view, 20, 5)
  eq(height, 5)
  eq(view.content_width, 18)
  eq(view:handle("last"), true)
  fits(view, 20, 5)
  eq(view:handle("click", 2, 3), true)
  eq(pos[1], 9)
  eq(pos[2], 3)
  eq(view:handle("click", 1, 20), true)
  eq(view.top, 1)
  fits(view, 20, 15)
  eq(height, 15)
  eq(view.content_width, 20)
  eq(view.bar, nil)
end

do
  -- One cells leaf equals the same row laid out from labels and spacers.
  local function same(w, cells, row, note)
    eq(row_text(cells, w), row_text(row, w), note .. " at " .. w)
    eq(ui.width(plain(row_text(cells, w))), w, note)
  end
  for _, w in ipairs{ 1, 3, 8, 9, 20 } do
    same(w, ui.cells{ gap = 1, { text = "a界b", width = 4, style = "accent" },
      { spans = { { "right", "muted" } }, width = 5, align = "right" } },
      ui.row{ ui.label{ text = "a界b", width = 4, style = "accent" }, ui.spacer{ width = 1 },
        ui.label{ spans = { { "right", "muted" } }, width = 5, align = "right" }, ui.spacer{} }, "Fixed cells")
  end
  local wide = plain(row_text(ui.cells{ { text = "x", width = 2 }, { text = "/long/path", tail = true } }, 8))
  eq(wide, "x …/path", "The last cell takes the rest and keeps its end")
  local unsafe = row_text(ui.cells{ { text = "a\27[31mb\nc" } }, 12)
  eq(plain(unsafe), "a?[31mb?c   ", "Cells sanitize their text")
  local filled, band = 0, ui.cells{ background = "selection", gap = 2,
    { text = "a", width = 1 }, { text = "b", width = 1 } }
  for style, text in row_text(band, 9):gmatch("\27%[([%d;]*)m([^\27]*)") do
    if style:find(ui.theme.selection, 1, true) then filled = filled + ui.width(text) end
  end
  eq(filled, 9, "The background covers cells, gaps and the rest")
end
do
  -- A kept row is drawn once per width and theme, unless its content is live.
  local kept = ui.label{ cache = true, spans = { "kept" } }
  local first = kept:draw(8, 1)
  eq(kept:draw(8, 1), first, "The same width reuses the row")
  local wider = kept:draw(9, 1)
  assert(wider ~= first and ui.width(plain(wider[1])) == 9, "Another width draws again")
  ui.set_theme()
  assert(kept:draw(9, 1) ~= wider, "Another theme draws again")
  for _, name in ipairs{ "spans", "text" } do
    local draws = 0
    local live = ui.label{ cache = true, [name] = function() draws = draws + 1 return { "x" .. draws } end }
    live:draw(8, 1)
    eq(plain(live:draw(8, 1)[1]), "x2      ", "Live " .. name .. " are read in every frame")
  end

  -- A fill keeps its width with a wide glyph, a pattern or no visible glyph.
  eq(plain(row_text(ui.fill{ glyph = "界" }, 5)), "界界 ")
  eq(plain(row_text(ui.fill{ glyph = "-=" }, 5)), "-=-= ")
  eq(plain(row_text(ui.fill{ glyph = "" }, 3)), "   ")

  -- The backdrop keeps every cell in place when a card cuts a wide character.
  local page = { "\27[31ma界b\27[0m", "second" }
  eq(plain(row_text(ui.backdrop{ page = page, x = 0, y = 0 }, 2)), "a ")
  eq(plain(row_text(ui.backdrop{ page = page, x = 2, y = 0 }, 4)), " b  ")
  eq(plain(row_text(ui.backdrop{ page = page, x = 3, y = 1 }, 5)), "ond  ")
  local sheet = ui.compose(ui.sheet{ page = page, margin = 1 }, 8, 3)
  eq(plain(sheet[1]), " a界b   ")
  eq(plain(sheet[3]), "        ", "A sheet fills the rows its page leaves out")
end
do
  -- A span with a width is a column of its row.
  local columns = { { "PID", "muted", width = 5 }, { 42, "text", width = 4, align = "right" },
    { "界界界", width = 4 }, "|" }
  eq(ui.measure(columns), 14)
  eq(plain(row_text(ui.label{ spans = columns }, 16)), "PID    42界… |  ")
  local records = ui.records{ items = { "a" }, render = function() return { columns } end }
  eq(plain(records:draw(18, 1, true)[1]), "❯ PID    42界… |  ", "The selected row keeps its columns")
  -- In the detail of a list row, spans without a style look as its text would.
  for _, selected in ipairs({ true, false }) do
    local function drawn(detail, style)
      return row_text(ui.list_row(30, { label = "a", detail = detail, detail_style = style }, selected, true), 30)
    end
    eq(plain(drawn{ "PID 7", { "3%", width = 5, align = "right" } }), plain(drawn("PID 7   3%")))
    for _, style in ipairs({ false, "warning" }) do
      eq(drawn({ { "PID 7" } }, style or nil), drawn("PID 7", style or nil))
      eq(drawn({ { "PID 7", "danger" } }, style or nil), drawn("PID 7", "danger"))
    end
  end

  -- A text view scrolls a node that is taller than the pane, with its clicks.
  local pressed, word
  local tall = ui.text_view{ text = "", scrollbar = true, render = function()
    local rows = ui.column{ height = 6 }
    for i = 1, 5 do
      rows[i] = ui.label{ text = function() return word or "row " .. i end }
    end
    rows[6] = ui.plot{ height = 1, stretch = true, series = { { values = { 1, 2 } } },
      on_sample = function(i) pressed = i end }
    return rows
  end }
  assert(plain(tall:draw(12, 3, true)[1]):find("^row 1"))
  tall:handle("last")
  local shown = tall:draw(12, 3, true)
  assert(plain(shown[1]):find("^row 4") and plain(shown[2]):find("^row 5"), plain(shown[1]))
  eq(tall:counter(), "4/6")
  word = "changed"
  assert(plain(tall:draw(12, 3, true)[1]):find("^changed"), "A live row of a scrolled node stays live")
  eq(tall:handle("click", 1, 2), false)
  assert(tall:handle("click", 3, 1) and pressed, "A click reaches the chart under it")

  -- With focus_border, a card shows that its body has the keyboard.
  local inside, other = ui.list{ items = { "a" } }, ui.list{ items = { "b" }, height = 1 }
  local page = ui.app{ focus = inside,
    body = ui.column{ other, ui.card{ title = "Box", focus_border = true, body = inside } } }
  local lit = ui.paint(ui.theme.border_focus, "╭─")
  assert(page:frame(20, 8)[2]:find(lit, 1, true), "The border follows the focus")
  page.focus = other
  assert(not page:frame(20, 8)[2]:find(lit, 1, true))
end
do
  -- A footer is a list of rows that know their cells; the counter shares the last.
  local hints = { ui.actions_hint, { "Ctrl+R", "Refresh" }, ui.close_hint }
  for _, w in ipairs{ 1, 8, 14, 30, 60 } do
    local rows, frame = ui.footer(w, { hints = hints, wrap = true, height = 20 }), {}
    for _, row in ipairs(rows) do assert(row.axis == "width" and row.cells <= w, "Footer rows fit " .. w) end
    ui.place_footer(frame, #rows + 1, w, rows, w >= 30 and "3/9" or nil, true)
    for i = 1, #rows + 1 do assert(ui.width(plain(frame[i])) <= w, plain(frame[i])) end
    if w >= 30 then eq(plain(frame[#frame]):sub(-3), "3/9") end
  end
end
do
  -- Row renderers hand over spans or nodes; controls in either never reach the terminal.
  local events = { { id = 1, text = "one\27]0;x\7" }, { id = 2, text = "two" } }
  local feed = ui.activity_feed{ heading = function() return { title = "Activity" } end,
    render = function(event) return event.id == 1 and { { event.text, "text" } } or ui.label{ text = event.text } end }
  feed:update("scope", events)
  local lines = feed:draw(16, 4, false)
  assert(plain(lines[1]):find("^Activity ─"), plain(lines[1]))
  eq(plain(lines[3]):gsub("%s+$", ""), "one?]0;x?")
  eq(plain(lines[4]):gsub("%s+$", ""), "two")
end
do
  -- Leaves fill their rectangle, sanitize their text and report a caret.
  eq(plain(ui.compose(ui.label{ text = "a\27[31mb", background = "input" }, 8, 2)[1]), "a?[31mb ")
  eq(plain(ui.compose(ui.label{ text = "/long/name", tail = true }, 5, 1)[1]), "…name")
  eq(plain(ui.compose(ui.row{ ui.label{ spans = { { "ab", "title" }, "c" } }, ui.spacer{ width = 1 },
    ui.fill{ glyph = "│", width = 2 } }, 7, 2)[2]), "     ││")
  fits(ui.fill{ glyph = "─" }, 9, 3)
  fits(ui.spacer{ background = "selection" }, 4, 2)
  local row = plain(ui.compose(ui.content("\27[31mred\7"), 20, 1)[1])
  eq(row:gsub("%s+$", ""), "?[31mred?", "A renderer's text is text, never codes")

  -- A component builds nodes. Its focused child draws the caret, and its
  -- mouse targets come from the layout.
  local name = ui.field{ value = "abc" }
  local form = ui.component({ height = 2, focusable = true }, {
    build = function()
      return ui.column{ ui.label{ text = "Name" }, ui.row{ ui.spacer{ width = 3 }, name } }, name
    end,
    placed = function(self, boxes)
      for _, child in ipairs(boxes) do if child.node == name then self.at = child end end
    end,
  })
  name:handle("last")
  local lines, y, x = form:draw(12, 2, true)
  eq(#lines, 2) eq(y, 2) eq(x, 7) eq(form.at.x, 4)
  local _, hidden_y = form:draw(12, 2, false)
  eq(hidden_y, nil, "no caret without the focus")
  local head = ui.component({}, { build = function() return ui.column{
    ui.row{ height = 1, ui.label{ text = "left" }, ui.label{ text = "end", width = 3 } }, ui.fill{ height = 1 } } end })
  lines = head:draw(20, 2, false, 12)
  eq(plain(lines[1]), "left     end", "the row that shares its end has its own layout")
  eq(ui.width(plain(lines[2])), 20)
  local under = { ui.line(6, { "abcdef" }), ui.line(6, { "ghijkl" }) }
  ui.place(under, ui.label{ text = "XY", style = "accent" }, 3, 2, 2)
  eq(plain(under[1] .. under[2]), "abcdefghXYkl")
end
do
  -- A card hosts any widget: focus, caret, text selection and nested reads.
  local inside = ui.field{ value = "abc" }
  local card = ui.card{ title = "Edit", body = inside }
  local page = ui.app{ body = ui.column{ ui.label{ text = "top" }, card }, hints = {} }
  local _, row, col = page:frame(20, 8)
  eq(page.focus, inside, "the card's child takes the focus")
  eq(row, 3) eq(col, 6)
  page:handle("click", 3, 4)
  page:handle("drag", 3, 6)
  eq(inside:selected_text(), "bc", "the pointer selects text inside the border")
  page:handle("release", 3, 6)
  page:handle("text", "X")
  eq(inside.value, "aX")
  local runs, killed = 0, 0
  local host = { exec = { start = function()
    runs = runs + 1
    return { running = function() return true end, kill = function() killed = killed + 1 end }
  end } }
  local read = ui.label{ text = "loading", effect = function(_, exec) exec{ "read" } end }
  local inner = ui.component({}, { build = function() return ui.column{ ui.label{ text = "head" }, read } end })
  local press = ui.card{ title = "Press", body = ui.card{ body = inner }, on_press = function() end }
  local other = ui.app{ host = host, body = ui.column{ press, ui.label{ text = "x" } }, hints = {} }
  local function pass() other:frame(30, 12) other:poll_named(math.huge) end
  pass() pass()
  eq(runs, 1, "a read nested in components starts once")
  read.hidden = true pass()
  eq(killed, 1, "a hidden child stops its read")
  read.hidden = nil pass()
  eq(runs, 2)
  press.disabled = true pass()
  eq(killed, 2, "a disabled parent stops nested reads")
  press.disabled = nil pass()
  eq(runs, 3)
  press.body = ui.label{ text = "gone" } pass()
  eq(killed, 3, "a removed child stops its read")
  press.body = inner pass()
  other:shutdown()
  eq(killed, 4, "closing the page stops nested reads")
end

print("Passed " .. checks .. " UI checks")
