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
  local function keep(text) strings[#strings + 1] = { text = text, line = line } end
  while at <= #source do
    local two, char = source:sub(at, at + 1), source:sub(at, at)
    local level = source:match("^%[(=*)%[", two == "--" and at + 2 or at)
    if level then
      local close = select(2, source:find("]" .. level .. "]", at, true)) or #source
      local text = source:sub(at, close)
      if two ~= "--" then keep(text) end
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
