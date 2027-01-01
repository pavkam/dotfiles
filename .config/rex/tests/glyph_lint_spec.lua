-- A migrated folder writes no symbol into a string: every icon, mark, arrow, key cap and emoji comes from
-- ui.glyphs (lib/ui/glyph.lua, registry in lib/ui/theme.lua). Add a folder here when it is done.
-- Allowed in code: ASCII, the typography of prose (… — – “ ” ‘ ’), box drawing and block elements (U+2500-259F)
-- and braille (U+2800-28FF), which are drawing primitives. Comments may say anything.
-- Run with: busted (from .config/rex)
local migrated = { "plugins/start_menu", "plugins/tasks", "plugins/activity", "plugins/notes", "plugins/browser", "plugins/mesh", "plugins/tmux", "plugins/agent_usage", "plugins/files", "lib/ui", "lib", "lib/dot", "lib/dot/sys", "lib/dot/tools" }

-- The registry is the one file that has the symbols, the demo shows them off, the cat is a drawing.
local exempt = { ["lib/ui/theme.lua"] = true, ["lib/ui/demo.lua"] = true, ["plugins/start_menu/cat.lua"] = true }

local prose = { ["…"] = true, ["—"] = true, ["–"] = true, ["“"] = true, ["”"] = true, ["‘"] = true, ["’"] = true }

local function files(dir)
  local list = io.popen("ls " .. dir .. "/*.lua 2>/dev/null")
  local found = {}
  for name in list:lines() do found[#found + 1] = name end
  list:close()
  return found
end

local function drawing(symbol)
  local code = utf8.codepoint(symbol)
  return (code >= 0x2500 and code <= 0x259F) or (code >= 0x2800 and code <= 0x28FF) or code == 0xFE0F
end

describe("glyph lint", function()
  for _, folder in ipairs(migrated) do
    it(folder .. " takes its symbols from ui.glyphs", function()
      local problems = {}
      for _, path in ipairs(files(folder)) do
        local number = 0
        if not exempt[path] then
          for line in io.lines(path) do
            number = number + 1
            local code = line:gsub("%-%-.*$", "")
            for symbol in code:gmatch(utf8.charpattern) do
              if #symbol > 1 and not prose[symbol] and not drawing(symbol) then
                problems[#problems + 1] = path .. ":" .. number .. " writes " .. symbol .. "; use ui.glyphs"
              end
            end
          end
        end
      end
      assert.same({}, problems)
    end)
  end
end)
