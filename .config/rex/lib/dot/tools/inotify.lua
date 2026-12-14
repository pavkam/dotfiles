-- inotifywait (Linux): block until something changes, in one process.
local M = {}

function M.available(sys_backend) return sys_backend:which("inotifywait") ~= nil end

-- Waits up to seconds for a write, move, create or delete in dir. Returns
-- false without waiting when inotifywait is missing.
function M.wait(sys_backend, dir, seconds)
  if not M.available(sys_backend) or seconds < 1 then return false end
  sys_backend:run({ "inotifywait", "-qq", "-t", tostring(math.floor(seconds)), "-e", "close_write",
    "-e", "moved_to", "-e", "create", "-e", "delete", "--", dir }, { timeout = seconds + 5 })
  return true
end

return M
