local json = require("json")
local system = require("tasks_system")
return function(block, pid, program, args)
  assert(system.block(block) and tostring(pid):match("^[1-9]%d*$"),"Invalid Rex pane or Codex process")
  local dir=(os.getenv("XDG_STATE_HOME") or os.getenv("HOME").."/.local/state").."/rex/task-contacts"
  local path=dir.."/"..block:sub(7)..".json"
  if args.thread then
    assert(system.uuid(args.thread),"Expected a Codex thread UUID")
    assert(system.run({"mkdir","-p","-m","700",dir}))
    local thread=args.thread:lower()
    system.atomic(path,json.encode({pid=tostring(pid),thread=thread}))
    return {block_id=block,thread=thread}
  end
  local registered=json.decode(system.read(path) or "{}")
  assert(tostring(registered.pid)==tostring(pid) and system.uuid(registered.thread),
    "This Codex process has no registered thread. Run task_contact from the receiving agent")
  assert(type(args.message)=="string" and args.message:find("%S"),"A peer message needs text")
  local result,err=system.run({program,"queue","--thread",registered.thread,"--message="..args.message})
  assert(result,err)
  return {queued=true,thread=registered.thread,receipt=result:match("^%s*(.-)%s*$")}
end
