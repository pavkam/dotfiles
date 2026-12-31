-- Watch the directories a Files pane shows and report which ones changed.
-- Local Linux uses a one-shot inotifywait job that exits on the first event;
-- other hosts and SSH locations compare directory mtimes every few seconds,
-- read by the Files backend ("files mtimes") on the location's host.
-- Nothing blocks input: every command runs as a background job.
local M = {}
local events = "create,delete,move,modify,attrib"

function M.new(ui, fs, rex, opts)
  opts = opts or {}
  local limit, debounce, every = opts.limit or 32, opts.debounce or 0.15, opts.every or 2
  local w = { paths = {}, key = "", mode = nil, changed = {}, due = nil }
  local starter = opts.start or (type(rex.exec) == "table" and rex.exec.start)
  local reads = ui.effects(opts.start and { exec = { start = opts.start } } or rex)
  local inotify_ok

  -- opts.has_inotify answers for tests; otherwise a PATH lookup, no process.
  local function has_inotify()
    if inotify_ok == nil then
      if opts.has_inotify ~= nil then inotify_ok = opts.has_inotify
      else inotify_ok = require("dot.tools.inotify").available(ui.here()) end
    end
    return inotify_ok
  end

  local function stop_job()
    if w.job and w.job:running() then w.job:kill() end
    w.job = nil
  end

  -- The mtimes of a host as a job. Over SSH that can take several steps, such as
  -- the look for a live master, and none of them may wait here.
  local function mtimes_job(host, paths)
    local args, answer, done = { "mtimes" }, nil, false
    for _, path in ipairs(paths) do args[#args + 1] = path end
    reads:effect("mtimes", function(exec)
      local text = fs.backend_run({ host = host, path = paths[1] }, args, { timeout = 10 }, exec)
      answer, done = { ok = text ~= nil, stdout = text }, true
    end, { on_error = function() done = true end })
    return {
      running = function() reads:poll_named() return not done end,
      wait = function() return answer end,
      kill = function() reads:cancel_effects() end,
    }
  end

  local function start(clock)
    stop_job()
    if #w.paths == 0 or not starter then return end
    w.next_start = (clock or 0) + 1
    if w.mode == "inotify" then
      local argv = { "inotifywait", "-q", "-t", "60", "-e", events, "--format", "%w" }
      for _, path in ipairs(w.paths) do argv[#argv + 1] = path end
      w.job = starter(argv, { timeout = 65 })
    else
      w.job = mtimes_job(w.host, w.paths)
    end
  end

  -- Watch these paths on host (nil for local). Restarts only when they change.
  function w:set(host, paths, clock)
    local list = {}
    for i = 1, math.min(limit, #paths) do list[i] = paths[i] end
    local key = (host or "") .. "\0" .. table.concat(list, "\0")
    if key == self.key and self.job then return end
    self.key, self.host, self.paths, self.mtimes = key, host, list, nil
    self.mode = (not host and has_inotify()) and "inotify" or "stat"
    self.last_stat = nil
    start(clock or os.clock())
  end

  function w:stop()
    stop_job()
    self.key, self.paths = "", {}
  end

  -- Start no new watch job before clock until (a busy folder rests between
  -- re-lists). A change during the hold ends the running job; it restarts
  -- once the hold is over.
  function w:hold(until_clock) self.hold_until = until_clock end
  -- Never respawn the watcher more than once a second, even before a hold.
  local function held(clock)
    return (w.hold_until and clock < w.hold_until) or (w.next_start and clock < w.next_start)
  end

  -- Returns the set of changed paths once their debounce has passed.
  -- interval scales the stat cadence (the app's idle and hidden backoff).
  function w:poll(clock, interval)
    clock = clock or os.clock()
    local job = self.job
    if job and not job:running() then
      local result = job:wait()
      self.job = nil
      if self.mode == "inotify" then
        if result and result.ok then
          local path = (result.stdout or ""):match("^([^\n]*)") or ""
          path = path:gsub("/$", "")
          self.changed[path ~= "" and path or self.paths[1]] = true
          self.due = self.due or clock + debounce
        elseif not result or result.code ~= 2 then
          -- inotifywait failed (limits, permissions): fall back to mtimes.
          self.mode = "stat"
        end
        if held(clock) then self.restart = true else start(clock) end
      else
        local mtimes = {}
        for line in ((result and result.ok and result.stdout) or ""):gmatch("[^\n]+") do mtimes[#mtimes + 1] = line end
        if self.mtimes and #mtimes == #self.paths then
          for i, path in ipairs(self.paths) do
            if mtimes[i] ~= self.mtimes[i] then
              self.changed[path] = true
              self.due = self.due or clock + debounce
            end
          end
        end
        if #mtimes == #self.paths then self.mtimes = mtimes end
        self.last_stat = clock
      end
    end
    if self.restart and not held(clock) and not self.job then
      self.restart = nil
      start(clock)
    end
    if self.mode == "stat" and not self.job and #self.paths > 0 and not held(clock)
        and (not self.last_stat or clock - self.last_stat >= (interval or every)) then
      start(clock)
    end
    if self.due and clock >= self.due then
      local changed = self.changed
      self.changed, self.due = {}, nil
      return changed
    end
  end

  return w
end

return M
