-- One authority clock serves all projects, independently of open Tasks panes.
local next_due, signal = 0, nil
-- An already-running supervisor can still supply the previous helper filename.
local script = (rex.args.script:match("^(.*/)") or "") .. "reminders.lua"
local tick = { rex.args.lua or "lua", script, "--tick", rex.args.database }
rex.every(1, function()
  local file = assert(io.open(rex.args.signal, "r"))
  local stamp = file:read("*a")
  file:close()
  if stamp == signal and os.time() < next_due then return end
  signal = stamp
  local result, err = rex.exec(tick, { timeout = 90 })
  if not result or not result.ok then error(err or (result and result.stderr) or "Reminder timer failed") end
  local delay = assert(rex.json.decode(result.stdout)).delay
  if type(delay) == "number" then
    next_due = os.time() + delay
  else
    rex.stop()
  end
end)
