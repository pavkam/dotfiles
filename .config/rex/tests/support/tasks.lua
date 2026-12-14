-- Shared fixtures for the Tasks busted specs: temporary directories, git and
-- the same store.lua CLI that Rex runs.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/support/")
local plugin = root .. "/plugins/tasks"
package.path = plugin .. "/?.lua;" .. package.path

local system, json = require("tasks_system"), require("json")
local stdlib = require("rocks").require("posix.stdlib", "luaposix")
local dir, file, path = require("pl.dir"), require("pl.file"), require("pl.path")

local M = { plugin = plugin, store = plugin .. "/store.lua", env = {} }

-- A fresh physical temporary directory, removed by the returned cleanup.
function M.tmpdir()
  local base = (os.getenv("TMPDIR") or "/tmp"):gsub("/$", "")
  local made = assert(stdlib.mkdtemp(base .. "/rex-tasks-XXXXXX"))
  return assert(stdlib.realpath(made)), function() dir.rmtree(made) end
end

function M.write(target, text)
  assert(dir.makepath(path.dirname(target)))
  assert(file.write(target, text))
end

function M.git(...)
  local out, err = system.run({ "git", "-c", "user.name=Test", "-c", "user.email=user@example.invalid",
    "-c", "commit.gpgsign=false", ... })
  return assert(out, err)
end

-- Runs argv with M.env; returns stdout or raises stderr.
function M.run(argv, input)
  local command = { "env" }
  for name, value in pairs(M.env) do command[#command + 1] = name .. "=" .. value end
  for _, word in ipairs(argv) do command[#command + 1] = word end
  local out, err = system.run(command, input)
  if not out then error(err, 0) end
  return out
end

function M.invoke(argv, request)
  return json.decode(M.run(argv, request ~= nil and json.encode(request) or nil))
end

function M.board(directory)
  return M.invoke({ "lua", M.store, "--resolve", "local", directory, "" }).repository .. "/.tasks"
end

-- A CLI client acting as one agent in one directory, like a Rex pane.
function M.tracker(block, agent, directory)
  return function(request)
    request.pane_name = ""
    if directory then request.repository = directory end
    return M.invoke({ "lua", M.store, block or "", agent or "" }, request)
  end
end

return M
