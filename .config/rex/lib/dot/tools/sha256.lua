-- SHA-256 through sha256sum (coreutils) or shasum (macOS), one process for
-- many files. Callers keep a pure-Lua fallback for when neither exists.
local M = {}

local function hasher(sys_backend)
  if sys_backend.sha256_argv == nil then
    sys_backend.sha256_argv = (sys_backend:which("sha256sum") and { "sha256sum" })
      or (sys_backend:which("shasum") and { "shasum", "-a", "256" }) or false
  end
  return sys_backend.sha256_argv
end

function M.available(sys_backend) return hasher(sys_backend) ~= false end

-- Digests of files in order, or nil when no tool is installed. Fails when the
-- tool does not answer for every file.
function M.files(sys_backend, paths)
  local base = hasher(sys_backend)
  if not base then return nil end
  local argv = {}
  for _, word in ipairs(base) do argv[#argv + 1] = word end
  argv[#argv + 1] = "--"
  for _, path in ipairs(paths) do argv[#argv + 1] = path end
  local result = sys_backend:run(argv)
  if not result.ok then error("sha256 failed: " .. (result.stderr or ""), 0) end
  local digests = {}
  for digest in result.stdout:gmatch("(%x+)  [^\n]*") do digests[#digests + 1] = digest:lower() end
  if #digests ~= #paths then error("sha256 returned " .. #digests .. " digests for " .. #paths .. " files", 0) end
  return digests
end

function M.file(sys_backend, path)
  local digests = M.files(sys_backend, { path })
  return digests and digests[1] or nil
end

return M
