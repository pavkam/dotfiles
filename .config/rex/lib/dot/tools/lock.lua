-- Advisory file locks shared with other Tasks clients: flock(1) on Linux,
-- lockf(1) on macOS. Both take a BSD flock(2) lock that fcntl locks cannot
-- see, so the lock is held by a child that runs cat under the lock tool and
-- echoes a byte back once it holds it. Closing its stdin releases the lock,
-- also when this process dies. Needs the posix backend (spawn).
local M = {}

function M.argv(sys_backend, path, wait)
  local seconds = tostring(wait or 12)
  if sys_backend:sysname() == "Darwin" then
    return { "/usr/bin/lockf", "-k", "-t", seconds, path, "cat" }
  end
  return { "flock", "-x", "-w", seconds, path, "cat" }
end

-- Runs fn while holding an exclusive lock on path (created owner-only).
function M.with(sys_backend, path, fn, opts)
  opts = opts or {}
  local wait = opts.wait or 12
  local holder, why = sys_backend:spawn(M.argv(sys_backend, path, wait), { umask = "077" })
  if not holder then error("Could not start the lock helper: " .. tostring(why), 0) end
  holder:write("1\n")
  local echoed = holder:read_line(wait + 2)
  if echoed ~= "1" then
    holder:close_stdin()
    holder:kill()
    holder:wait()
    error("Could not acquire Tasks lock: " .. path, 0)
  end
  local result = table.pack(pcall(fn))
  holder:close_stdin()
  holder:wait()
  if not result[1] then error(result[2], 0) end
  return table.unpack(result, 2, result.n)
end

return M
