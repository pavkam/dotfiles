-- Reads of several steps in Rex's own Lua, whose coroutines and jobs behave
-- unlike plain Lua's. Run with: rex do "$PWD/.config/rex/tests/ui_read_steps.lua"
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/")
local ui = dofile(root .. "/lib/ui.lua")
local checks = 0
local function eq(actual, expected, message)
  checks = checks + 1
  if actual ~= expected then
    error((message or "check") .. ": expected " .. tostring(expected) .. ", got " .. tostring(actual), 2)
  end
end

local function two_steps(exec)
  local first, problem = exec({ "echo", "one" }, { timeout = 5 })
  if not first then return nil, problem end
  local second
  second, problem = exec({ "echo", "two" }, { timeout = 5 })
  if not second then return nil, problem end
  return first.stdout .. second.stdout
end

local function finish(page, done)
  for _ = 1, 200 do
    if done() then return end
    page:poll_work(os.clock())
    rex.exec({ "sleep", "0.01" })
  end
  error("The read never ended", 2)
end

for _, inside in ipairs({ "the main loop", "a refresh", "a query's answer" }) do
  local answer, problem, ended
  local page
  local function read()
    page:read_async(two_steps, nil, function(value, err)
      answer, problem, ended = value, err, true
      return true
    end, true)
  end
  page = ui.app{ host = rex, body = ui.label{ text = "x" }, hints = { ui.close_hint },
    on_refresh = inside == "a refresh" and read or nil }
  if inside == "the main loop" then read()
  elseif inside == "a refresh" then page:refresh("initial")
  else
    page:observe("first", { key = "first", fetch = function(exec) return exec({ "true" }).ok end }, read)
  end
  finish(page, function() return ended end)
  eq(problem, nil, "A read from " .. inside)
  eq(answer, "one\ntwo\n", "A read from " .. inside)
end

print("ui_read_steps: " .. checks .. " checks passed")
