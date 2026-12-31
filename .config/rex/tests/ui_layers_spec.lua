-- Composites and viewers describe content. Only the leaf layer turns it into
-- terminal cells. This reads the sources, so it covers code no test draws.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local root = tasks.root

-- The leaf layer: cell helpers, colours, motion, the leaf widgets and the
-- compositor. Adding a file here is a design decision, not a way out.
local leaves = { ["lib/ui.lua"] = true, ["lib/ui/theme.lua"] = true, ["lib/ui/motion.lua"] = true,
  ["lib/ui/text.lua"] = true, ["lib/ui/compose.lua"] = true }

-- What is left to move. A number may only go down, and a file that reaches
-- zero leaves the list. New files start at zero.
local debt = {}

-- Names that return or change finished terminal text. "rendered" is the bridge
-- for renderers that still return strings.
local painters = { "line", "paint", "splice", "statusline", "glow_line", "append_section", "divider", "loading_line",
  "rendered" }

local function read(path)
  local file = assert(io.open(root .. "/" .. path))
  local text = file:read("*a")
  file:close()
  return text
end

-- Drop comments and blank the strings. Returns the code and the strings.
local function split(source)
  local code, strings, at = {}, {}, 1
  while at <= #source do
    local two, char = source:sub(at, at + 1), source:sub(at, at)
    local level = source:match("^%[(=*)%[", two == "--" and at + 2 or at)
    if level then
      local close = select(2, source:find("]" .. level .. "]", at, true)) or #source
      local text = source:sub(at, close)
      if two ~= "--" then strings[#strings + 1] = text end
      code[#code + 1] = (text:gsub("[^\n]", ""))
      at = close + 1
    elseif two == "--" then
      at = source:find("\n", at, true) or #source + 1
    elseif char == '"' or char == "'" then
      local stop = at + 1
      while stop <= #source and source:sub(stop, stop) ~= char do
        stop = stop + (source:sub(stop, stop) == "\\" and 2 or 1)
      end
      strings[#strings + 1] = source:sub(at + 1, stop - 1)
      code[#code + 1], at = '""', stop + 1
    else
      code[#code + 1], at = char, at + 1
    end
  end
  return table.concat(code), strings
end

local function count(source)
  local code, strings = split(source)
  local total = 0
  for _, name in ipairs(painters) do
    -- A reference counts too, so an alias does not hide a call.
    for before, after in code:gmatch("()%f[%w_]ui%s*%.%s*" .. name .. "()%f[^%w_]") do
      local defines = code:sub(1, before - 1):match("function%s+$")
        or code:sub(after):match("^%s*=[^=]")
      if not defines then total = total + 1 end
    end
  end
  -- Only a leaf has a draw method of its own.
  for _ in code:gmatch("%f[%w_]draw%s*=%s*[^=%s]") do total = total + 1 end
  for _ in code:gmatch("function%s+[%w_.]+[.:]draw%s*%(") do total = total + 1 end
  for _, text in ipairs(strings) do
    -- Building a colour code, not a pattern that strips one or a key sequence.
    if text:find("^\\27%[$") or text:find("^\\27%[[%d;]*m") then total = total + 1 end
  end
  return total
end

local function sources()
  local files = {}
  local list = assert(io.popen("cd '" .. root:gsub("'", "'\\''") .. "' && find lib plugins -name '*.lua' | sort"))
  for path in list:lines() do files[#files + 1] = path end
  list:close()
  return files
end

describe("Toolkit layers", function()
  it("sees painting through spacing, aliases and escape codes, and ignores text", function()
    assert.are.equal(1, count("local x = ui.line(4, {})"))
    assert.are.equal(1, count("local paint = ui . paint"))
    assert.are.equal(1, count('local red = "\\27[31m"'))
    assert.are.equal(1, count('local esc = "\\27["'))
    assert.are.equal(1, count("ui.widget({ draw = function(_, w) return {} end })"))
    assert.are.equal(1, count("function list:draw(w, h) return self.rows end"))
    assert.are.equal(1, count("return ui.rendered{ rows = rows }"))
    assert.are.equal(0, count("-- ui.line(4)\n--[[ ui.paint() ]] local s = 'ui.line(4)'"))
    assert.are.equal(0, count("ui.lines(text) ui.line_count = 2 function ui.line(w) end"))
    assert.are.equal(0, count("if a.draw == b then a:draw(1) end"))
    assert.are.equal(0, count('text:gsub("\\27%[[%d;]*m", "") local up = "\\27[5~"'))
  end)

  it("keeps composites out of the leaf files", function()
    -- There the count below does not see them.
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

  it("paints only in the leaf layer", function()
    local files, wrong = sources(), {}
    assert.is_true(#files > 60, "The sources were not found")
    local known = {}
    for _, path in ipairs(files) do
      known[path] = true
      if not leaves[path] then
        local found, allowed = count(read(path)), debt[path] or 0
        if found > allowed then
          wrong[#wrong + 1] = ("%s paints %d times, allowed %d. Compose a leaf instead."):format(path, found, allowed)
        elseif found < allowed then
          wrong[#wrong + 1] = ("%s is down to %d. Lower its number from %d."):format(path, found, allowed)
        end
      end
    end
    for path in pairs(debt) do if not known[path] then wrong[#wrong + 1] = path .. " is no longer a file" end end
    assert.are.equal("", table.concat(wrong, "\n"))
  end)
end)
