-- A local board can wait 12 seconds for the lock before it even starts
-- reading the snapshot. Allow time for both, including after a long poll.
local store = {}

function store.options(input, remote, wait)
  return { stdin = input, timeout = (remote and 24 or 20) + (wait or 0) }
end

local function busy(result, err)
  local text = err and err:find("%S") and err or (result and result.stderr) or ""
  return not (result and result.ok) and text:find("Could not acquire Tasks lock:", 1, true)
end

-- One more attempt for an interactive read that never got the board lock.
-- Background polls already retry. Writes must never be replayed.
function store.read(view, argv, options, done, foreground)
  if not foreground then return view:read_async(argv, options, done, false) end
  return view:read_async(argv, options, function(result, err)
    if not busy(result, err) then return done(result, err) end
    local notice = view:notify("Task board busy · Retrying", "warning")
    return view:read_async(argv, options, function(reply, problem)
      if view.notice == notice then view:notify(nil) end
      return done(reply, problem)
    end, true)
  end, true)
end

-- The same for a query, whose exec suspends until the reply is there.
function store.fetch(exec, argv, options, view)
  local result, err = exec(argv, options)
  if not busy(result, err) then return result, err end
  local notice = view:notify("Task board busy · Retrying", "warning")
  result, err = exec(argv, options)
  if view.notice == notice then view:notify(nil) end
  return result, err
end

-- The second result identifies temporary failures for the board refresh loop.
function store.problem(result, err)
  if result and result.timed_out then return "Task board took too long. Refresh before retrying.", true end
  if busy(result, err) then return "Task board is busy", true end
  if err and err:find("%S") then return err end
  local text = result and result.stderr
  if text and text:find("%S") then return text end
end

return store
