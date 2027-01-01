-- A migrated plugin writes no symbol into a string: icons and marks come from ui.glyphs (lib/ui/glyph.lua).
-- Add a plugin's folder to `migrated` when it is done. Keyboard hints (↵ ← →) and box drawing are not icons.
-- Run with: busted (from .config/rex)
local migrated = { "start_menu", "tasks", "activity", "notes", "browser", "mesh", "files" }
-- Pictures are not icons: the cat's sparkles and hearts are part of its drawing.
local art = { ["plugins/start_menu/cat.lua"] = true }

-- Symbols that belong in the registry of lib/ui/theme.lua, as ui.glyphs.NAME.
local symbols = "●○◷◉▲✓✗↑↓↗├└›▪◇◈⌘✳▣♥♫♙↻⌂✦≡⇄▶▸▾"

local function files(dir)
  local list = io.popen("ls " .. dir .. "/*.lua 2>/dev/null")
  local found = {}
  for name in list:lines() do found[#found + 1] = name end
  list:close()
  return found
end

describe("glyph lint", function()
  for _, plugin in ipairs(migrated) do
    it(plugin .. " takes its symbols from ui.glyphs", function()
      local problems = {}
      for _, path in ipairs(files("plugins/" .. plugin)) do
        local number = 0
        if art[path] then goto next_file end
        for line in io.lines(path) do
          number = number + 1
          local code = line:gsub("%-%-.*$", "")
          for symbol in code:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
            if #symbol > 1 and symbols:find(symbol, 1, true) then
              problems[#problems + 1] = path .. ":" .. number .. " writes " .. symbol .. "; use ui.glyphs"
            end
          end
        end
        ::next_file::
      end
      assert.same({}, problems)
    end)
  end
end)
