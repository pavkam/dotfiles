-- Files directory watcher: inotify one-shot jobs, mtime fallback, debounce,
-- restarts and SSH routing. Fake jobs; no files or processes are touched.
local root = debug.getinfo(1, "S").source:gsub("^@", ""):match("^(.*)/tests/") or "."
local ui = dofile(root .. "/lib/ui.lua")
local watch = dofile(root .. "/plugins/files/watch.lua")
local checks = 0
local function check(ok, msg) checks = checks + 1 assert(ok, msg) end

local function fake(has_inotify)
  local jobs = {}
  local rex_fake = { exec = setmetatable({}, { __call = function() error("watch must not run commands to detect inotify") end }) }
  local function start(argv, opts)
    local job = { argv = argv, opts = opts, alive = true }
    function job:running() return self.alive end
    function job:wait() return self.result end
    function job:kill() self.alive, self.killed = false, true end
    function job:finish(result) self.alive, self.result = false, result end
    jobs[#jobs + 1] = job
    return job
  end
  local commands = {}
  local fs = { backend_run = function(loc, args, options, exec)
    assert(args[1] == "mtimes")
    commands[#commands + 1] = loc
    local result = exec({ "via", loc.host or "local", args[1] }, options)
    return result and result.ok and result.stdout or nil
  end }
  return watch.new(ui, fs, rex_fake, { start = start, has_inotify = has_inotify }), jobs, commands
end

-- Local with inotify: one job per watch set, restart after each event, debounce.
local w, jobs = fake(true)
w:set(nil, { "/src", "/src/lib" }, 0)
check(#jobs == 1 and jobs[1].argv[1] == "inotifywait" and jobs[1].argv[#jobs[1].argv] == "/src/lib", "Watch every path with inotifywait")
w:set(nil, { "/src", "/src/lib" }, 0)
check(#jobs == 1, "The same set keeps its job")
jobs[1]:finish({ ok = true, stdout = "/src/lib/\n" })
check(w:poll(1.0) == nil and #jobs == 2 and jobs[2].alive, "Restart at once and wait out the debounce")
local changed = w:poll(1.2)
check(changed and changed["/src/lib"], "Report the changed directory after the debounce")
check(w:poll(1.4) == nil, "Report each change once")
jobs[2]:finish({ ok = false, code = 2 })
check(w:poll(2) == nil and #jobs == 3, "A timeout restarts quietly")
w:set(nil, { "/elsewhere" }, 3)
check(jobs[3].killed and #jobs == 4, "A new watch set replaces the old job")
local many = {}
for i = 1, 40 do many[i] = "/d" .. i end
w:set(nil, many, 4)
check(#jobs[5].argv - 8 == 32, "Cap the watch at 32 paths")
jobs[5]:finish({ ok = false, code = 1, stderr = "upper limit on inotify watches" })
w:poll(5)
check(jobs[6].argv[1] == "via", "Fall back to mtimes when inotify fails")
w:stop()
check(jobs[6].killed, "Stop kills the job")

-- A hold keeps a busy folder from respawning the watcher after every event.
local h, hjobs = fake(true)
h:set(nil, { "/busy" }, 0)
h:hold(10)
hjobs[1]:finish({ ok = true, stdout = "/busy\n" })
h:poll(1)
check(#hjobs == 1, "No restart during the hold")
h:poll(5)
check(#hjobs == 1, "Still held")
h:poll(11)
check(#hjobs == 2 and hjobs[2].alive, "Restart once the hold ends")

-- SSH or no inotify: compare mtimes on the location's host every interval.
local s, sjobs, commands = fake(false)
s:set("box", { "/w", "/w/a" }, 0)
check(sjobs[1].argv[2] == "box" and commands[1].host == "box", "Stat on the SSH host")
sjobs[1]:finish({ ok = true, stdout = "100\n200\n" })
check(s:poll(0.5) == nil, "The first sample is the baseline")
check(s:poll(1, 2) == nil and #sjobs == 1, "Wait for the interval")
s:poll(2.6, 2)
check(#sjobs == 2, "Sample again after the interval")
sjobs[2]:finish({ ok = true, stdout = "100\n201\n" })
check(s:poll(2.7, 2) == nil, "Debounce the change")
changed = s:poll(3.0, 2)
check(changed and changed["/w/a"] and not changed["/w"], "Only the changed directory is reported")
print("Files watch passed (" .. checks .. " checks)")
