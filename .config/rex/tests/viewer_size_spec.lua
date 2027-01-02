-- Rex compiles a viewer as one function, and its Lua stops at about 200 locals ("register overflow (too many
-- local variables)"), which plain busted does not notice. Keep the top level of the big viewers clear of it:
-- put new helpers in a table that already exists (H, images).
-- Run with: busted (from .config/rex)
local limit = 190

describe("viewer size", function()
  for _, path in ipairs({ "plugins/tasks/viewer.lua", "plugins/mesh/viewer.lua", "plugins/mesh/model.lua", "plugins/mesh/calls.lua",
    "plugins/mesh/callform.lua" }) do
    it(path .. " keeps its top-level locals under the limit Rex compiles", function()
      -- Every name counts: `local a, b = …` takes two, a `local function` one.
      local count = 0
      for line in io.lines(path) do
        local names = line:match("^local function%s+[%w_]+") and "x" or line:match("^local%s+([%w_,%s]-)%s*=") or line:match("^local%s+([%w_,%s]+)$")
        if names then
          for _ in names:gmatch("[%w_]+") do count = count + 1 end
        end
      end
      assert.is_true(count <= limit, path .. " has " .. count .. " top-level locals; Rex stops at about 200")
    end)
  end
end)
