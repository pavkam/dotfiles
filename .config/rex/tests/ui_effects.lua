-- Cancellable reads, component lifetimes and independent requests.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local jobs, checks = {}, 0
local function check(ok, message)
  checks = checks + 1
  assert(ok, message)
end
local host = { exec = {} }
function host.exec.start(argv)
  if argv[1] == "missing" then return nil, "missing command" end
  local job = { value = argv[1] }
  function job:running() return not self.ready end
  function job:kill() self.killed = true end
  function job:wait()
    check(self.ready and not self.killed, "Never wait for a running or cancelled job")
    return { ok = true, stdout = self.value }
  end
  jobs[#jobs + 1] = job
  return job
end

local query, output = "first", {}
local content = ui.label{ text = "loading", debounce = 1,
  effect_key = function() return query end,
  effect = function(node, exec, value)
    local result = exec({value})
    output[#output + 1] = result.stdout
    node.text = result.stdout
  end }
local card = ui.card{ title = "Results", body = content }
local page = ui.app{ host = host, body = card, on_refresh = function(self, reason)
  local result = self:exec({reason})
  local done = self:exec({result.stdout .. " done"})
  output[#output + 1] = done.stdout
end }
local function draw() page:frame(48, 10) end
draw()
query = "second"
draw()
check(#jobs == 0, "Mount and change defer the read")
page:poll_named(math.huge)
check(#jobs == 1 and jobs[1].value == query, "Only the latest dependency is used")
draw()
page:poll_named(math.huge)
check(#jobs == 1, "Repainting does not restart a read")
page:refresh("old")
page:refresh("new")
check(jobs[2].killed and not jobs[1].killed and #output == 0, "Replace only the active refresh")
jobs[3].ready = true
page:poll_named()
check(jobs[4].value == "new done" and #output == 0, "Dependent commands suspend separately")
jobs[1].ready, jobs[4].ready = true, true
check(page:poll_named() and not page.readers and #output == 2, "Both reads publish and settle")
check(content.text == query, "The mounted component receives its result")
content.disabled = true
draw()
content.disabled = false
draw()
page:poll_named(math.huge)
check(#jobs == 5, "Re-enabling mounts the effect again")
card.hidden = true
draw()
check(jobs[5].killed and not page.readers, "Hiding a parent cancels nested effects")
card.hidden = false
draw()
page:poll_named(math.huge)
query = "third"
draw()
check(jobs[6].killed, "Dependency changes cancel in-flight reads immediately")
page:refresh()
local group = ui.effects(host)
group:effect("sample", function(exec) exec({"sample"}) end)
page.on_exit = function() group:cancel_effects() end
page:shutdown()
check(jobs[8].killed and not group.readers, "Shutdown cancels an independent sampler")
check(jobs[7].killed and not page.readers and not page.mounted_effects, "Closing removes running and delayed effects")
page:effect("error", function(exec)
  local result, err = exec({"missing"})
  check(not result and err == "missing command", "Command startup errors reach the component")
end)
print("ui_effects: " .. checks .. " checks passed")
