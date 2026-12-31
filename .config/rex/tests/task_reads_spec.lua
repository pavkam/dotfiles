-- Background reads of the Tasks board, drawn by the real viewer against a fake
-- Rex host. Nothing here reaches a board or a pane.
-- Run with: busted (from .config/rex)
local tasks = require("tests.support.tasks")
local ui = dofile(tasks.root .. "/lib/ui.lua")

describe("Lane totals", function()
  local page, host, revision, lanes, lists, drawing

  local function settle()
    local lines
    for _ = 1, 4 do
      page:on_tick(os.time() + 3)
      page:poll_work(os.clock() + 1)
      drawing = true
      lines = page:frame(100, 20)
      drawing = false
    end
    for i, line in ipairs(lines) do lines[i] = line:gsub("\27%[[%d;]*m", "") end
    return table.concat(lines, "\n")
  end

  before_each(function()
    revision, lists, drawing = 1, 0, false
    lanes = { ok = true, stdout = { items = {
      { id = 3, parent = 1, title = "Beds", completed = 1, total = 3 },
      { id = 4, parent = 1, title = "Paths", completed = 1, total = 1 },
    } } }
    local items = {
      -- Two lanes, of which the first page has one.
      { id = 1, kind = "project", title = "Garden", total = 2, completed = 0, effective_status = "open", version = 1 },
      { id = 3, kind = "lane", title = "Beds", parent = 1, project = 1, total = 3, completed = 1,
        effective_status = "open", version = 1 },
    }
    host = { session_id = "test", block_id = "viewer",
      json = { encode = function(value) return value end, decode = function(value) return value end },
      session = { list_blocks = function() return { blocks = {} } end },
      block = { call = function() return {} end },
      call = function() return {} end,
      exec = { start = function(_, options)
        assert.is_false(drawing, "A frame started a command")
        local request = options and options.stdin or {}
        if request.op == "list" then lists = lists + 1 end
        local since, answer = request.since, nil
        return { kill = function() end,
          running = function() return since ~= nil and since == revision end,
          wait = function()
            if request.op == "list" then answer = lanes
            else answer = { ok = true, stdout = { revision = revision, items = items } } end
            return answer
          end }
      end } }
    page = tasks.launch(ui, host, { store = "store", source_block = "fixture", board = "local" })
  end)

  it("counts every task of a project with one read for each revision", function()
    settle()
    assert.are.equal(1, lists)
    local screen = settle()
    assert.matches("2/4", screen)
    assert.are.equal(1, lists)
    revision = 2
    settle()
    assert.are.equal(2, lists)
  end)

  it("keeps the board and waits for the next revision after a failure", function()
    lanes = { ok = false, stderr = "Offline" }
    assert.matches("Garden", settle())
    local screen = settle()
    assert.are.equal(1, lists)
    assert.not_matches("Offline", screen)
    assert.not_matches("2/4", screen)
    revision = 2
    settle()
    assert.are.equal(2, lists)
  end)
end)
