local ui = ...

-- The table without this key, or nil when nothing is left. Rex holds on to every key
-- that a table has ever had, with all it refers to, and an effect or an observer can
-- be named after a widget. So the rest moves to a new table. Meant for a few names.
function ui.without(names, key)
  local rest
  for name, value in pairs(names or {}) do
    if name ~= key then
      rest = rest or {}
      rest[name] = value
    end
  end
  return rest
end

-- A named effect owns one chain of reads. Only its current job is live.
-- A replacement drops the continuation as well as cancelling the process.
local effects = {}
function ui.effects(host)
  return ui.widget({ host = host }, effects)
end

function effects:cancel_named(key)
  local task = self.readers and self.readers[key]
  if not task then return end
  self.readers = ui.without(self.readers, key)
  if task.job and task.job:running() then task.job:kill() end
end

function effects:cancel_effects()
  for key in pairs(self.readers or {}) do self:cancel_named(key) end
  self.mounted_effects = nil
end

-- Detach before resuming so a completion may schedule its own successor.
local function resume(owner, key, task, ...)
  if task.done then return task.done(...) ~= false end
  if not task.thread then task.thread = coroutine.create(task.run) end
  local outer, refreshing = owner.effect_exec, owner.refreshing
  owner.effect_exec = task.execute
  if key == "refresh" then owner.refreshing = true end
  local ok, job = coroutine.resume(task.thread, ...)
  owner.effect_exec, owner.refreshing = outer, refreshing
  if not ok then
    if not task.on_error then error(job, 0) end
    task.on_error(job)
    return false
  end
  if coroutine.status(task.thread) == "dead" then return job ~= false end
  task.job = assert(job, "An effect must yield a job")
  owner.readers = owner.readers or {}
  owner.readers[key] = task
  return false
end

function effects:effect(key, run, opts)
  self:cancel_named(key)
  local host = self.host or rex
  local executor = host and host.exec
  local function execute(argv, options)
    if type(executor) ~= "table" or not executor.start then return executor(argv, options) end
    local job, err = executor.start(argv, options)
    if not job then return nil, err end
    return coroutine.yield(job)
  end
  local task = { run = function() return run(execute) end, execute = execute, on_error = opts and opts.on_error }
  -- Rex cancels a coroutine's context on return. Create nested effects from
  -- the main loop, so their continuations can outlive the triggering read.
  local thread, main = coroutine.running()
  if (opts and opts.delay) or (thread and not main and type(executor) == "table" and executor.start) then
    task.due = os.clock() + (opts and opts.delay or 0)
    self.readers = self.readers or {}
    self.readers[key] = task
  elseif resume(self, key, task) then
    self.needs_frame = true
  end
  if self.readers and self.readers[key] and self.pulse and not (opts and opts.quiet) then self:pulse() end
  return true
end

function effects:read_named(key, argv, options, done)
  self:cancel_named(key)
  local exec = (self.host or rex).exec
  if type(exec) ~= "table" or not exec.start then
    self.needs_frame = true
    return done(exec(argv, options))
  end
  local job, err = exec.start(argv, options)
  if not job then
    self.needs_frame = true
    return done(nil, err)
  end
  self.readers = self.readers or {}
  self.readers[key] = { job = job, done = done }
  if self.pulse then self:pulse() end
end

function effects:poll_named(now)
  local ready
  for key, task in pairs(self.readers or {}) do
    if task.due and (now or os.clock()) >= task.due or task.job and not task.job:running() then
      ready = ready or {}
      ready[key] = task
    end
  end
  local changed = false
  for key, task in pairs(ready or {}) do
    if self.readers and self.readers[key] == task then
      self.readers = ui.without(self.readers, key)
      if task.due then
        task.due = nil
        changed = resume(self, key, task) or changed
      else
        local job = task.job
        task.job = nil
        changed = resume(self, key, task, job:wait()) or changed
      end
      if not self.readers and self.pulse then changed = true end
    end
  end
  return changed
end

-- Run one effect to its end, waiting for each of its commands.
function effects:finish_named(key)
  while self.readers and self.readers[key] do
    local task = self.readers[key]
    self.readers = ui.without(self.readers, key)
    if task.due then
      task.due = nil
      resume(self, key, task)
    else
      local job = task.job
      task.job = nil
      resume(self, key, task, job:wait())
    end
  end
end

-- Widgets declare an effect and an optional dependency. Run after paint,
-- once per visible, enabled lifetime or when the dependency changes.
function effects:sync_effects(boxes)
  local previous, active = self.mounted_effects
  local function visit(children)
    for _, box in ipairs(children) do
      local node = box.node
      if not node.disabled then
        if node.effect then
          active = active or {}
          local value = ui.resolve(node.effect_key, node)
          local prior = previous and previous[node]
          if not prior or prior.value ~= value or prior.run ~= node.effect then
            prior = { value = value, run = node.effect }
            self:effect(node, function(exec) return prior.run(node, exec, value, self) end,
              { delay = node.debounce or 0, quiet = true })
          end
          active[node] = prior
        end
        if node.child_boxes then visit(node.child_boxes) end
      end
    end
  end
  visit(boxes)
  if previous then
    for node in pairs(previous) do
      if not (active and active[node]) then self:cancel_named(node) end
    end
  end
  self.mounted_effects = active
end
