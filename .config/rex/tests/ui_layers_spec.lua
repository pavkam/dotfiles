-- Composites and viewers describe content. Only the leaf layer turns it into
-- terminal cells. This reads the sources, so it covers code no test draws.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local root = tasks.root

-- The leaf layer: cell helpers, colours, motion, the leaf widgets and the
-- compositor. Adding a file here is a design decision, not a way out.
local leaves = { ["lib/ui.lua"] = true, ["lib/ui/theme.lua"] = true, ["lib/ui/motion.lua"] = true,
  ["lib/ui/text.lua"] = true, ["lib/ui/compose.lua"] = true }

-- Names that return or change finished terminal text. Only a leaf uses them.
local painters = { "line", "paint", "splice", "statusline", "glow_line" }

-- Painters and bridges that are gone. No file brings them back, a leaf neither.
local removed = { "append_section", "divider", "loading_line", "rendered", "row_content", "section_line" }

local function read(path)
  local file = assert(io.open(root .. "/" .. path))
  local text = file:read("*a")
  file:close()
  return text
end

-- Drop comments and blank the strings, keeping every line. Returns the code and
-- the strings, each with the line it starts on.
local function split(source)
  local code, strings, at, line = {}, {}, 1, 1
  local function keep(text, long) strings[#strings + 1] = { text = text, line = line, long = long } end
  while at <= #source do
    local two, char = source:sub(at, at + 1), source:sub(at, at)
    local level = source:match("^%[(=*)%[", two == "--" and at + 2 or at)
    if level then
      local close = select(2, source:find("]" .. level .. "]", at, true)) or #source
      local text = source:sub(at, close)
      if two ~= "--" then keep(text, true) end
      local breaks = text:gsub("[^\n]", "")
      code[#code + 1], line = breaks, line + #breaks
      at = close + 1
    elseif two == "--" then
      at = source:find("\n", at, true) or #source + 1
    elseif char == '"' or char == "'" then
      local stop = at + 1
      while stop <= #source and source:sub(stop, stop) ~= char do
        stop = stop + (source:sub(stop, stop) == "\\" and 2 or 1)
      end
      local text = source:sub(at + 1, stop - 1)
      keep(text)
      local breaks = text:gsub("[^\n]", "")
      code[#code + 1], at, line = '""' .. breaks, stop + 1, line + #breaks
    else
      code[#code + 1], at = char, at + 1
      if char == "\n" then line = line + 1 end
    end
  end
  return table.concat(code), strings
end

local function line_of(code, at) return select(2, code:sub(1, at - 1):gsub("\n", "")) + 1 end

-- Every use or definition of one of the names, also through an alias or with
-- spaces.
local function uses(code, names, found)
  for _, name in ipairs(names) do
    for at in code:gmatch("()%f[%w_]ui%s*%.%s*" .. name .. "%f[^%w_]") do
      found[#found + 1] = { line = line_of(code, at), what = "ui." .. name }
    end
  end
end

-- Where a file outside the leaf layer makes terminal text itself.
local function painting(source)
  local code, strings = split(source)
  local found = {}
  uses(code, painters, found)
  -- Only a leaf has a draw method of its own.
  for _, pattern in ipairs({ "()%f[%w_]draw%s*=%s*[^=%s]", "()function%s+[%w_.]+[.:]draw%s*%(" }) do
    for at in code:gmatch(pattern) do found[#found + 1] = { line = line_of(code, at), what = "draw" } end
  end
  for _, string in ipairs(strings) do
    -- Building a colour code, not a pattern that strips one or a key sequence.
    local text = string.text:gsub("^\\0?27", "\27"):gsub("^\\x1[bB]", "\27")
    if text:find("^\27%[$") or text:find("^\27%[[%d;]*m") then
      found[#found + 1] = { line = string.line, what = "a colour code" }
    end
  end
  return found
end

local function bridges(source)
  local found = {}
  uses(split(source), removed, found)
  return found
end

-- Where a file puts finished rows together itself: it joins a row of a frame, of
-- a box or of ui.compose with other text. compose.lua alone does that, so
-- widths, gaps and overlays have one owner.
local function assembly(source)
  local code, found = split(source), {}
  local rows = { frame = true, shown = true }
  for name in code:gmatch("%f[%w_]local%s+([%w_]+)[%w_,%s]*=%s*ui%s*%.%s*compose%s*%(") do rows[name] = true end
  local row = "%f[%w_]([%w_]+)%s*(%b[])"
  local at = 1
  for line in (code .. "\n"):gmatch("(.-)\n") do
    local joined
    for name, rest in line:gmatch(row .. "%s*([^\n]*)") do
      -- frame[1] = a .. b, but not frame[a .. b] = c.
      local value = rest and line:match("%f[%w_]" .. name .. "%s*%b[]%s*=%s*([^=].*)$")
      if rows[name] and value and value:find("..", 1, true) then joined = name end
    end
    for name in line:gmatch(row .. "[%s%)]*%.%.") do if rows[name] then joined = name end end
    for name in line:gmatch("%.%.[%s%(]*[%w_.]-" .. row) do if rows[name] then joined = name end end
    if line:find("ui%s*%.%s*compose%s*%b()[^%.]*%.%.") then joined = "ui.compose" end
    if joined then found[#found + 1] = { line = at, what = "a finished row of " .. joined } end
    at = at + 1
  end
  return found
end

-- Where a file makes padding, gaps or rules itself by repeating blanks or
-- glyphs, or by padding text to a width. Spans and nodes of the leaf layer do
-- that. Repeating a pattern or a control key is no display.
local function padding(source)
  local code, strings = split(source)
  local literals, found, at = {}, {}, 0
  for _, string in ipairs(strings) do
    if not string.long then literals[#literals + 1] = string end
    if string.text:find("%%%-?%d+s") or string.text:find("%%%-?%%d+s") then
      found[#found + 1] = { line = string.line, what = "a padded format" }
    end
  end
  -- Give each blanked string its number, so that a call can look its text up.
  code = code:gsub('""', function() at = at + 1 return '"' .. at .. '"' end)
  local function shows(what)
    local number = what:match('^[%s%(]*"(%d+)"')
    if not number then return true end
    local text = literals[tonumber(number)].text
    return text:find("^ +$") ~= nil or text:find("^[\128-\255]+$") ~= nil
  end
  local function add(position, what) found[#found + 1] = { line = line_of(code, position), what = what } end
  for position, what in code:gmatch("()%f[%w_]string%s*%.%s*rep%s*%(([^\n,]*)") do
    -- Tabs become blanks in the text itself, which is content.
    local tab = code:sub(math.max(1, position - 40), position - 1):match('gsub%s*%(%s*"(%d+)"%s*,%s*$')
    if shows(what) and not (tab and literals[tonumber(tab)].text == "\\t") then add(position, "string.rep") end
  end
  for position, what in code:gmatch('()(%(%s*"%d+"%s*%))%s*:%s*rep%s*%(') do
    if shows(what) then add(position, "a repeated string") end
  end
  for position in code:gmatch("()%f[%w_]ui%s*%.%s*fit_?%a*%s*%([^\n]-,%s*true%s*%)") do
    add(position, "a padded fit")
  end
  return found
end

-- Where a file runs a command and waits for it, so that nothing else moves.
local function blocking(source)
  local code, found = split(source), {}
  for _, call in ipairs({ "rex%s*%.%s*exec", "host%s*%.%s*exec", "io%s*%.%s*popen", "os%s*%.%s*execute" }) do
    -- Also as (exec or rex.exec)(argv).
    for at in code:gmatch("()%f[%w_]" .. call .. "%s*%)?%s*%(") do
      found[#found + 1] = { line = line_of(code, at), what = "a command that blocks" }
    end
  end
  return found
end

-- Where a file reads around the queries: with the old readers, a first read by
-- hand, or the private parts of the cache.
local function around_queries(source)
  local code, strings = split(source)
  local found, literals, at = {}, {}, 0
  for _, string in ipairs(strings) do if not string.long then literals[#literals + 1] = string.text end end
  for _, name in ipairs({ "read_async", "search_async", "read_search_json" }) do
    for position in code:gmatch("()%f[%w_]" .. name .. "%s*%(") do
      found[#found + 1] = { line = line_of(code, position), what = name }
    end
  end
  for _, name in ipairs({ "entry", "request", "cancel_fetch" }) do
    for position in code:gmatch("():%s*" .. name .. "%s*%(") do
      found[#found + 1] = { line = line_of(code, position), what = "the private " .. name .. " of the query cache" }
    end
  end
  code = code:gsub('""', function() at = at + 1 return '"' .. at .. '"' end)
  for position, number in code:gmatch('():%s*refresh%s*%(%s*"(%d+)"') do
    if literals[tonumber(number)] == "initial" then
      found[#found + 1] = { line = line_of(code, position), what = "a first read by hand" }
    end
  end
  return found
end

-- The effects of a file, by the name each one starts with.
local function effects(source)
  local code, strings = split(source)
  local found, literals, at = {}, {}, 0
  for _, string in ipairs(strings) do if not string.long then literals[#literals + 1] = string.text end end
  code = code:gsub('""', function() at = at + 1 return '"' .. at .. '"' end)
  for position, name in code:gmatch("()[:.]%s*effect%s*%(%s*([^,%s)]*)") do
    local number = name:match('^"(%d+)"')
    found[#found + 1] = { line = line_of(code, position), name = number and literals[tonumber(number)] or name }
  end
  -- A widget can bring one along, which starts when it is shown.
  for position in code:gmatch("()%f[%w_]effect%s*=[^=]") do
    found[#found + 1] = { line = line_of(code, position), name = "of a widget" }
  end
  return found
end

-- Rex keeps the keys and values of a weak table for ever.
local function weak(source)
  local code, found = split(source), {}
  for at in code:gmatch("()%f[%w_]__mode%f[^%w_]") do
    found[#found + 1] = { line = line_of(code, at), what = "a weak table" }
  end
  return found
end

-- What may wait for a command: an action that opens a pane, a program of its
-- own, and the two files whose functions take the exec of the read that asks.
local waits = { ["plugins/activity/forward.lua"] = "called by the action that opens Activity",
  ["plugins/files/directory_panes.lua"] = "exec", ["plugins/files/location.lua"] = "exec",
  ["plugins/tasks/messages.lua"] = "a program", ["plugins/tmux/bridge.lua"] = "a program" }

-- An effect is a step that somebody asked for once, not data on display. A new
-- name here is a decision: what is shown and can go stale is a query.
local steps = {
  ["plugins/files/browser.lua"] = { worktree = "opens one", commit = "looks where to go" },
  ["plugins/files/commander.lua"] = { ["pane-label"] = "names the pane", ["pane-events"] = "does what a pane asks",
    folder = "goes to one", visit = "goes to one from a prompt", look = "waits for a new pane",
    focus = "goes to a pane", compare = "marks files" },
  ["plugins/files/transfer_ui.lua"] = { choice = "checks the chosen pane" },
  ["plugins/files/watch.lua"] = { mtimes = "asks what changed" },
  ["plugins/tasks/viewer.lua"] = { tab = "waits until the tab stays" },
}

-- Blanks that belong to a text: what a program has written to a terminal, and
-- the hex dump of a file.
local texts = { ["plugins/tasks/messages.lua"] = true, ["plugins/files/file_panes.lua"] = true }

local function sources()
  local files = {}
  local list = assert(io.popen("cd '" .. root:gsub("'", "'\\''") .. "' && find lib plugins -name '*.lua' | sort"))
  for path in list:lines() do files[#files + 1] = path end
  list:close()
  return files
end

local function report(path, found, advice)
  local lines = {}
  for i, item in ipairs(found) do lines[i] = ("%s:%d uses %s. %s"):format(path, item.line, item.what, advice) end
  return table.concat(lines, "\n")
end

describe("Toolkit layers", function()
  local function count(source) return #painting(source) end

  it("sees painting through spacing, aliases and escape codes, and ignores text", function()
    assert.are.equal(1, count("local x = ui.line(4, {})"))
    assert.are.equal(1, count("local paint = ui . paint"))
    assert.are.equal(1, count('local red = "\\27[31m"'))
    assert.are.equal(1, count('local esc = "\\27["'))
    assert.are.equal(2, count('local a, b = "\\x1b[1m", "\\027[0m"'))
    assert.are.equal(1, count("function ui.line(w) end"))
    assert.are.equal(1, count("ui.widget({ draw = function(_, w) return {} end })"))
    assert.are.equal(1, count("function list:draw(w, h) return self.rows end"))
    assert.are.equal(0, count("-- ui.line(4)\n--[[ ui.paint() ]] local s = 'ui.line(4)'"))
    assert.are.equal(0, count("ui.lines(text) ui.line_count = 2 row.line = 1"))
    assert.are.equal(0, count("if a.draw == b then a:draw(1) end"))
    assert.are.equal(0, count('text:gsub("\\27%[[%d;]*m", "") local up = "\\27[5~"'))
    assert.are.equal(1, #bridges("return ui.rendered{ lines = lines }"))
    assert.are.equal(1, #bridges("function ui.row_content(value) end"))
  end)

  it("sees finished rows that are joined by hand", function()
    local function joined(source) return #assembly(source) end
    assert.are.equal(1, joined("frame[row] = (frame[row] or '') .. pad .. line"))
    assert.are.equal(1, joined("frame [ 1 ] = left .. right"))
    assert.are.equal(1, joined("parts[i] = segment.pad .. (box.shown[segment.index] or blank)"))
    assert.are.equal(1, joined("local lines, _, _, col = ui.compose(field, w, 1)\nlocal row = left .. lines[1]"))
    assert.are.equal(1, joined("local top = ui.compose(node, w, 1)\nout = (top[1]) .. rest"))
    assert.are.equal(1, joined("local row = ui.compose(node, w, 1)[1] .. rest"))
    assert.are.equal(0, joined("frame[row] = line frame[2] = ui.compose(node, w, 1)[1]"))
    assert.are.equal(0, joined("local lines = {}\nlines[1] = 'Daily ' .. unit"))
    assert.are.equal(0, joined("local key = 'a' .. name .. frame_id"))
    assert.are.equal(0, joined("-- frame[1] = a .. b"))
  end)

  it("sees padding, gaps and rules made by hand, and ignores content", function()
    local function padded(source) return #padding(source) end
    assert.are.equal(1, padded('local pad = string.rep(" ", width - used)'))
    assert.are.equal(1, padded('spans[1] = { string . rep("─", room), "divider" }'))
    assert.are.equal(1, padded("local bar = string.rep(glyph, size)"))
    assert.are.equal(1, padded('local pad = (" "):rep(4)'))
    assert.are.equal(1, padded("title = ui.fit_head(item.title, room, true)"))
    assert.are.equal(1, padded('local text = ("%-20s"):format(name)'))
    assert.are.equal(0, padded('return (text:gsub("\\t", string.rep(" ", 4)))'))
    assert.are.equal(0, padded('local hex = ("%x"):rep(4) pane.write(string.rep("\\21", rows))'))
    assert.are.equal(0, padded('ui.fit_head(title, room) ("%02d:%s"):format(1, "a")'))
    assert.are.equal(0, padded('-- string.rep(" ", 4)'))
  end)

  it("sees commands that block and reads that go around the queries", function()
    assert.are.equal(1, #blocking("local result = rex.exec(argv)"))
    assert.are.equal(1, #blocking("local result = (exec or rex . exec)(argv, opts)"))
    assert.are.equal(2, #blocking("host.exec(where, argv) local f = io.popen(line)"))
    assert.are.equal(0, #blocking("rex.exec.start(argv) local target = { exec = rex.exec } if rex.exec then go() end"))
    assert.are.equal(0, #blocking("local result = exec(argv) work.exec(argv) -- rex.exec(argv)"))
    assert.are.equal(3, #around_queries("page:read_async(argv) fs.search_async(page) ui.read_search_json(page)"))
    assert.are.equal(2, #around_queries("cache:request(cache:entry(key))"))
    assert.are.equal(1, #around_queries("local a = 'x' app:refresh('initial')"))
    assert.are.equal(0, #around_queries("app:refresh() app:refresh('manual') backend.request(target) request(24)"))
    assert.are.same({ { line = 2, name = "folder" }, { line = 2, name = "name" } },
      effects("local a = 'x'\napp:effect('folder', run) owner:effect(name, run)"))
    assert.are.same({ { line = 1, name = "of a widget" } }, effects("header.effect = run if a.effect == b then end"))
    assert.are.equal(1, #weak("setmetatable({}, { __mode = 'k' })"))
    assert.are.equal(0, #weak("-- no __mode here"))
  end)

  it("names the line of each finding", function()
    local source = "--[[ a\nb ]]\nlocal s = 'x\\\ny'\nlocal t = [[\n]]\nui.paint(s)\nlocal c = '\\27[1m'"
    local found = painting(source)
    assert.are.same({ { line = 7, what = "ui.paint" }, { line = 8, what = "a colour code" } }, found)
  end)

  it("keeps composites out of the leaf files", function()
    -- The test below skips those files.
    local wrong = {}
    for path in pairs(leaves) do
      local code = split(read(path))
      for _, name in ipairs({ "footer", "place_footer", "divider_row", "surface", "panel", "card", "form", "list",
          "table", "tabs" }) do
        local defined = code:match("function%s+ui%." .. name .. "%s*%(")
          or code:match("%f[%w_]ui%." .. name .. "%s*=[^=]")
        if defined and not (name == "surface" and path == "lib/ui/compose.lua") then
          wrong[#wrong + 1] = "ui." .. name .. " is a composite, but sits in " .. path
        end
      end
    end
    assert.are.equal("", table.concat(wrong, "\n"))
  end)

  it("puts finished rows together only in the compositor", function()
    local wrong = {}
    for _, path in ipairs(sources()) do
      if not leaves[path] then
        local found = assembly(read(path))
        if #found > 0 then wrong[#wrong + 1] = report(path, found, "Let compose.lua place it.") end
      end
    end
    assert.are.equal("", table.concat(wrong, "\n"))
  end)

  local function by_hand(folder)
    local wrong = {}
    for _, path in ipairs(sources()) do
      if path:find("^" .. folder .. "/") and not leaves[path] and not texts[path] then
        local found = padding(read(path))
        if #found > 0 then wrong[#wrong + 1] = report(path, found, "Use width, align, a spacer or a fill.") end
      end
    end
    return table.concat(wrong, "\n")
  end

  it("leaves padding, gaps and rules of shared controls to the leaf layer", function()
    assert.are.equal("", by_hand("lib"))
  end)

  it("leaves padding, gaps and rules of plugins to the leaf layer", function()
    assert.are.equal("", by_hand("plugins"))
  end)

  local function plugins(check, advice)
    local wrong = {}
    for _, path in ipairs(sources()) do
      if path:find("^plugins/") then
        local found = check(read(path), path)
        if #found > 0 then wrong[#wrong + 1] = report(path, found, advice) end
      end
    end
    return table.concat(wrong, "\n")
  end

  it("lets no viewer wait for a command", function()
    local gone = {}
    assert.are.equal("", plugins(function(source, path)
      local found = path:find("/init%.lua$") and {} or blocking(source)
      if not waits[path] then return found end
      if #found == 0 then gone[#gone + 1] = path end
      return {}
    end, "Use the exec of a query, mutation or effect."))
    assert.are.same({}, gone, "Take these out of the list above")
  end)

  it("reads what is shown through queries", function()
    assert.are.equal("", plugins(around_queries, "Observe a query, and use ui.refetch and ui.read_state."))
  end)

  it("keeps effects to single steps that were looked at", function()
    local seen = {}
    assert.are.equal("", plugins(function(source, path)
      local found = {}
      for _, effect in ipairs(effects(source)) do
        seen[path .. " " .. effect.name] = true
        if not (steps[path] and steps[path][effect.name]) then
          found[#found + 1] = { line = effect.line, what = "a new effect, " .. effect.name }
        end
      end
      return found
    end, "Data on display is a query. Add a step that is asked for once to the list above."))
    local gone = {}
    for path, names in pairs(steps) do
      for name in pairs(names) do if not seen[path .. " " .. name] then gone[#gone + 1] = path .. " " .. name end end
    end
    assert.are.same({}, gone, "Take these out of the list above")
  end)

  it("has no weak tables, which Rex never empties", function()
    local wrong = {}
    for _, path in ipairs(sources()) do
      local found = weak(read(path))
      if #found > 0 then wrong[#wrong + 1] = report(path, found, "Keep the value on its owner.") end
    end
    assert.are.equal("", table.concat(wrong, "\n"))
  end)

  it("paints only in the leaf layer, and keeps the old bridges out of every file", function()
    local files, wrong = sources(), {}
    assert.is_true(#files > 60, "The sources were not found")
    for _, path in ipairs(files) do
      local source = read(path)
      if not leaves[path] then
        wrong[#wrong + 1] = report(path, painting(source), "Compose a leaf instead.")
      end
      wrong[#wrong + 1] = report(path, bridges(source), "It was removed. Return text, spans or a node.")
    end
    assert.are.equal("", (table.concat(wrong, "\n"):gsub("\n+", "\n"):gsub("^\n", ""):gsub("\n$", "")))
  end)
end)
