-- What a viewer that runs for days gives back: old answers, closed pages, finished
-- writes and effects. Rex holds on to every key that a table has ever had, which
-- other Lua versions don't, so this needs Rex and reads the size of its own process.
-- Run with: rex do "$PWD/tests/ui_memory.lua" (Linux only)
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")

-- The memory that this process holds, or nil without /proc.
local function megabytes()
  collectgarbage("collect")
  collectgarbage("collect")
  local file = io.open("/proc/self/status")
  if not file then return end
  local text = file:read("*a")
  file:close()
  return assert(tonumber(text:match("VmRSS:%s*(%d+) kB")), "No VmRSS in /proc/self/status") / 1024
end
if not megabytes() then print("ui_memory: skipped, there is no /proc here") return end

local rounds, steps, size = 5, 60, 150000
local function large(i) return tostring(i) .. ("a"):rep(size) end
local clock = 100

-- A host whose commands end when their job is told to.
local function fake_host()
  local host = { jobs = {} }
  host.exec = { start = function(argv)
    local job = { argv = argv }
    function job:running() return self.result == nil and not self.killed end
    function job:kill() self.killed = true end
    function job:wait() return self.result end
    host.jobs[#host.jobs + 1] = job
    return job
  end }
  function host:answer(text)
    for _, job in ipairs(self.jobs) do job.result = job.result or { ok = true, stdout = text } end
    self.jobs = {}
  end
  return host
end
local function pass(cache, seconds)
  clock = clock + (seconds or 0.1)
  cache:poll(clock)
end

local failed = 0
-- Every step makes something large and is done with it. Some memory comes and goes,
-- so it fails when half of what the later rounds made is still there.
local function check(name, step, after)
  local sizes = {}
  for round = 1, rounds do
    for i = 1, steps do step((round - 1) * steps + i) end
    if after then after() end
    sizes[round] = megabytes()
  end
  local grown, limit = sizes[rounds] - sizes[1], (rounds - 1) * steps * size / 1024 / 1024 / 2
  local ok = grown < limit
  if not ok then failed = failed + 1 end
  print(("%s %s: %+.0f MB, limit %.0f"):format(ok and "ok  " or "FAIL", name, grown, limit))
end

do
  local page = { host = fake_host() }
  local cache = ui.queries(page.host)
  check("answers nobody keeps", function(i)
    ui.observe(page, "answer", { key = { "test", i }, keep = 0, fetch = function() return large(i) end })
    pass(cache)
    assert(#ui.observed(page, "answer").data > size)
    ui.unobserve(page, "answer")
  end, function() pass(cache, 40) end)
end

do
  local host = fake_host()
  local cache, waiting = ui.queries(host), { host = host }
  ui.observe(waiting, "news", { key = "news", fetch = function(exec, context)
    context.wait()
    return exec({ "news" }).stdout
  end })
  pass(cache)
  check("answers beside a request that waits for news", function(i)
    local page = { host = host }
    ui.observe(page, "answer", { key = { "test", i }, keep = 0, fetch = function() return large(i) end })
    pass(cache)
    ui.release_queries(page)
  end, function() pass(cache, 40) end)
  assert(#host.jobs == 1 and not host.jobs[1].killed, "The request still waits")
end

do
  local host = fake_host()
  local cache, open = ui.queries(host), { host = host }
  local def = { key = "shared", stale = math.huge, fetch = function() return "same" end }
  ui.observe(open, "shared", def)
  pass(cache)
  check("closed pages that shared an open answer", function(i)
    local page = { host = host, text = large(i) }
    ui.observe(page, "shared", def, function() return page.text end)
    pass(cache)
    ui.release_queries(page)
  end)
  assert(ui.observed(open, "shared").data == "same")
end

do
  local host = fake_host()
  local cache = ui.queries(host)
  check("pages that close before their answer", function(i)
    local page = { host = host, text = large(i) }
    ui.observe(page, "slow", { key = { "slow", i }, keep = 0, fetch = function(exec)
      return page.text .. exec({ "slow" }).stdout
    end })
    pass(cache)
    ui.release_queries(page)
    host.jobs = {}
  end, function() pass(cache, 40) end)
end

do
  local host = fake_host()
  local cache, open = ui.queries(host), { host = host }
  local slow = ui.mutation(open, { run = function(exec) return exec({ "save" }).stdout end })
  slow:run("first")
  pass(cache)
  local held = table.remove(host.jobs)
  check("writes of closed pages, beside one that still runs", function(i)
    local page = { host = host, text = large(i) }
    local done
    ui.mutation(page, { run = function(exec, text) return exec({ "save", text }).stdout end,
      on_success = function() done = page.text end }):run(page.text)
    pass(cache)
    host:answer("saved")
    pass(cache)
    assert(done == page.text and not page.pending)
  end)
  held.result = { ok = true, stdout = "saved" }
  pass(cache)
  assert(slow.data == "saved" and cache.saves == 0, "The slow write ends well")
end

do
  local host = fake_host()
  local effects = ui.effects(host)
  effects:effect("long", function(exec) exec({ "long" }) end)
  local held = table.remove(host.jobs)
  check("effects of widgets that are gone, beside one that still runs", function(i)
    local node = { text = large(i) }
    effects:effect(node, function(exec) node.text = node.text .. exec({ "short" }).stdout end)
    host:answer("done")
    effects:poll_named(clock)
  end)
  assert(not held.killed and effects.readers.long)
end

print(failed == 0 and "ui_memory: passed" or "ui_memory: " .. failed .. " failed")
assert(failed == 0, "Memory of finished work stays")
