-- Run as one cancellable viewer read. Discovering nested SSH sessions and
-- shipping the backend can each require several remote round trips.
local ui = dofile(rex.args.ui_path)
local backend = require("dot.backend")
local where = ui.host.where(rex, rex.args.source_block)
if not where.ssh or where.fg_pid ~= rex.args.ssh.fg_pid then
  error("SSH connection changed or unavailable. Reopen Agent Tasks.", 0)
end
local target = { exec = rex.exec, host = ui.host, where = where }
local root = rex.args.repository
if not root then
  local cwd = where.via and where.cwd or rex.args.ssh.cwd or where.cwd or ""
  local result, err = backend.run(target, "tasks", { "--resolve", "local", cwd, "" }, { timeout = 15 })
  local ok, data = pcall(rex.json.decode, result and result.ok and result.stdout or "")
  root = ok and type(data) == "table" and type(data.repository) == "string" and data.repository or nil
  if not root then
    error("Cannot read the repository on " .. where.label .. ": " .. ((result and result.stderr ~= "" and result.stderr)
      or err or "SSH failed"):match("[^\n]*"), 0)
  end
end
local command, problem = backend.command(target, "tasks", { "--stdio" })
if not command then error("Cannot reach " .. where.label .. ": " .. tostring(problem), 0) end
return { path = root, host = where.label, id = rex.args.ssh.id, command = command }
