-- A local board can wait 12 seconds for the lock before it even starts
-- reading the snapshot. Allow time for both, including after a long poll.
local store = {}

function store.options(input, remote, wait)
  return { stdin = input, timeout = (remote and 24 or 20) + (wait or 0) }
end

function store.problem(result, err)
  if result and result.timed_out then return "Task board took too long. Refresh before retrying." end
  if err and err:find("%S") then return err end
  local text = result and result.stderr
  if text and text:find("%S") then return text end
end

return store
