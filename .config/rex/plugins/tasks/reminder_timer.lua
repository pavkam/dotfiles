-- One authority timer serves all its projects, independently of open Tasks panes.
local next_due, signal = 0, nil
rex.every(1, function()
  local file = assert(io.open(rex.args.signal, "r"))
  local stamp = file:read("*a")
  file:close()
  if stamp == signal and os.time() < next_due then return end
  signal = stamp
  local result, err = rex.exec({ rex.args.python, rex.args.script, "--tick", rex.args.state }, { timeout = 20 })
  if not result or not result.ok then error(err or (result and result.stderr) or "Reminder timer failed") end
  local delay = assert(rex.json.decode(result.stdout)).delay
  if type(delay) == "number" then
    next_due = os.time() + delay
  else
    rex.stop()
  end
end)
