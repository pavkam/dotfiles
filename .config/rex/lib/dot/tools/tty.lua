-- Terminal settings of the controlling terminal through stty, without a
-- shell redirect: GNU stty names the device with -F, BSD/macOS with -f.
local M = {}

function M.stty(sys_backend, ...)
  local flag = sys_backend:sysname() == "Darwin" and "-f" or "-F"
  local argv = { "stty", flag, "/dev/tty" }
  for _, word in ipairs({ ... }) do argv[#argv + 1] = word end
  local result, err = sys_backend:run(argv, { timeout = 5 })
  if not result then return nil, err end
  if not result.ok then return nil, result.stderr end
  return result.stdout
end

return M
