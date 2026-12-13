local system = require("system")
local json = require("json")
local repository = require("repository")
local M = { protocol = 2 }
local remote_env = 'export PATH="$PATH:$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin"; '
local plugin = '"${XDG_CONFIG_HOME:-$HOME/.config}/rex/plugins/tasks/store.lua"'

function M.alias(name)
  assert(type(name) == "string" and #name <= 128 and name:match("^[%w][%w_.%-]*$"),
    "Expected an SSH host alias containing letters, digits, dots, underscores or hyphens")
  return name
end

function M.hostname()
  return assert(system.run({ "hostname" })):match("^[^.%s]+")
end

function M.config_path()
  return (os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") .. "/.config")) .. "/rex/task-boards.json"
end

function M.settings(origin)
  local text = system.read(M.config_path())
  if not text then return { origin = M.alias(origin or M.hostname():lower()), boards = {} } end
  local config = json.decode(text)
  assert(type(config)=="table" and type(config.boards)=="table", "Invalid rex/task-boards.json")
  M.alias(config.origin)
  if config.ssh_config then
    assert(type(config.ssh_config)=="string" and system.expand(config.ssh_config):sub(1,1)=="/",
      "ssh_config must be an absolute path or start with ~/")
  end
  assert(not config.repositories or type(config.repositories)=="table", "Invalid repository map")
  return config
end

function M.route(board)
  M.alias(board)
  local config = M.settings()
  assert(config.boards[board], "Unknown task board: " .. board)
  return M.alias(config.boards[board]), config.origin, config, (config.repositories or {})[board]
end

function M.ssh(host, command, data, config, timeout)
  local args = { "ssh" }
  if config and config.ssh_config then
    args[#args+1] = "-F"
    args[#args+1] = system.expand(config.ssh_config)
  end
  for _,v in ipairs({ "-T","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes","-o","ConnectTimeout=5",
      "-o","ServerAliveInterval=5","-o","ServerAliveCountMax=2","--",M.alias(host),command }) do
    args[#args+1] = v
  end
  local out, err = system.run(args, data and json.encode(data) or nil, timeout or 25)
  assert(out, "SSH to " .. host .. " failed. Check the board before retrying a write. " .. (err or ""))
  local ok, result = pcall(json.decode,out)
  assert(ok and type(result)=="table", "Invalid Tasks reply from " .. host)
  return result
end

function M.participant(host, data)
  return M.ssh(host, remote_env .. "exec lua " .. plugin .. " --participant", data)
end

function M.identity(host, config)
  return M.ssh(host, remote_env .. "exec rex whoami --json", nil, config)
end

function M.notify(address, message)
  local block, dest = address:match("^([^@]+)@(.+)$")
  block = block or address
  if not system.block(block) then return false end
  local data = { message = message }
  local ok, result = pcall(function()
    if dest then
      return M.ssh(dest, remote_env .. "exec rex do -b " .. block .. " task_message --args - --json", data, M.settings())
    end
    return json.decode(assert(system.run({ "rex","do","-b",block,"task_message","--args","-","--json" },json.encode(data))))
  end)
  return ok and result.queued == true
end

local function qualify(row, host)
  for key,value in pairs(row) do
    if key == "block_id" or key == "owner_block" or key == "coordinator_block" then
      if system.block(value) then row[key]=value.."@"..host
      elseif type(value)=="table" then
        for side,id in pairs(value) do if system.block(id) then value[side]=id.."@"..host end end
      end
    elseif type(value)=="table" and value~=json.null then qualify(value,host) end
  end
end

function M.forward(board, block, agent, request, viewer, pane)
  local host, origin, config, target = M.route(board)
  assert(system.block(block),"Remote requests need the calling pane's full Rex block ID")
  request.repository = request.repository or target or repository.portable(request.directory)
  request.directory = nil
  local envelope = { protocol=M.protocol, origin=origin, block=block, agent=agent, request=request, pane_name=pane }
  local wait = request.timeout
  if wait == nil then wait = request.op == "wait" and 15 or 0 end
  assert(math.type(wait) == "integer" and wait >= 0 and wait <= 60, "timeout must be 0 through 60 seconds")
  local reply = M.ssh(host, remote_env .. "exec lua " .. plugin .. " --stdio", envelope, config, wait + 12)
  assert(reply.protocol==M.protocol,"Incompatible Tasks protocol on the SSH authority")
  assert(not reply.error, reply.error)
  assert(type(reply.result)=="table","Incomplete Tasks reply from the authority")
  qualify(reply.result,host)
  if viewer then reply.result.route={origin=origin,host=host} end
  return reply.result
end

-- A board in the repository a plain ssh pane is in. target comes from the
-- Rex action: path on that machine, host label, and the full ssh argv
-- (the pane's options) that runs this store with --stdio there.
function M.forward_pane(target, block, agent, request, viewer, pane)
  assert(type(target.path) == "string" and target.path:sub(1, 1) == "/", "Expected a remote repository path")
  assert(type(target.command) == "table" and target.command[1] == "ssh", "Expected an ssh command")
  assert(system.block(block), "Remote requests need the calling pane's full Rex block ID")
  local host = assert(type(target.host) == "string" and target.host:match("^[%w][%w_.:%-]*$") and target.host,
    "Invalid SSH host label")
  request.repository, request.directory = target.path, nil
  local envelope = { protocol=M.protocol, origin=M.settings().origin, block=block, agent=agent, request=request, pane_name=pane }
  local wait = request.timeout
  if wait == nil then wait = request.op == "wait" and 15 or 0 end
  assert(math.type(wait) == "integer" and wait >= 0 and wait <= 60, "timeout must be 0 through 60 seconds")
  local out, err = system.run(target.command, json.encode(envelope), wait + 12)
  assert(out, "SSH to " .. host .. " failed. Check the board before retrying a write. " .. (err or ""))
  local ok, reply = pcall(json.decode, out)
  assert(ok and type(reply) == "table", "Invalid Tasks reply from " .. host .. ". Install the Tasks plugin there.")
  assert(reply.protocol==M.protocol,"Incompatible Tasks protocol on " .. host)
  assert(not reply.error, reply.error)
  assert(type(reply.result)=="table","Incomplete Tasks reply from " .. host)
  qualify(reply.result,host)
  if viewer then reply.result.route={origin=M.hostname(),host=host,pane=true} end
  return reply.result
end

function M.receive(e, run)
  assert(type(e)=="table" and (e.protocol==1 or e.protocol==M.protocol),"Unsupported Tasks transport protocol")
  assert(system.block(e.block),"Remote requests need a full originating Rex block ID")
  assert(type(e.request)=="table" and e.request~=json.null and not json.is_array(e.request) and e.request.board==nil,"A peer request must target this authority directly")
  assert(type(e.request.repository)=="string" and e.request.repository~="","Set the authority repository on the calling host")
  return run(e.block.."@"..M.alias(e.origin),e.agent,e.request,e.pane_name or "")
end

return M
