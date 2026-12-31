-- The action runs on the viewing Mac, but Rex runs its bundled sidebar on
-- the service host. Only the former can bind a port on the viewer's loopback.
local M = {}
local here = require("dot.sys").at()
local cli = here:which("rex") or "rex"

local function known_host(rex, label)
  local list = rex.call("hosts.list", {})
  for _, host in ipairs(list and list.hosts or {}) do
    if host.label == label then return true end
  end
  return false
end

local function app_label(list, id)
  for _, client in ipairs(list and list.clients or {}) do
    if client.client_id == id and client.info and client.info.kind == "app" then
      return client.info.label
    end
  end
end

function M.route(rex, ctx)
  if not ctx.server then return end
  -- rex.call follows the remote session. rex.exec stays beside the app
  -- whose key opened Activity, where its client ID can be resolved.
  local result = rex.exec({ cli, "client", "ls", "--json" }, { timeout = 2 })
  local list = result and result.ok and rex.json.decode(result.stdout)
  return { server = ctx.server, client = app_label(list, ctx.client_id), id = ctx.client_id,
    hostname = here:hostname() }
end

-- Native app forwards use the app label. The CLI uses the computer name,
-- which can be different. Two computers can both listen on the same port.
function M.on_client(route, mapping)
  return not route or mapping.client == route.hostname or mapping.client == route.client
end

-- The command that asks the viewing Mac to listen, or nil and a reason.
function M.request(rex, route, target, port)
  if not route or not route.client or route.client == "" or not route.id then
    return nil, "Reopen Activity from the Mac that should listen"
  end
  -- Another Mac can take over the same terminal without restarting the
  -- bundled viewer. Don't silently send its request to the previous Mac.
  local listed = rex.session.list_blocks{}
  for _, block in ipairs(listed and listed.blocks or {}) do
    if block.block_id == rex.block_id and block.owner then
      local owner = app_label(rex.call("client.list", {}), block.owner)
      if owner and owner ~= route.client then return nil, "Reopen Activity on " .. owner end
    end
  end
  if not known_host(rex, route.client) then
    return nil, "No Rex host for " .. route.client .. " on " .. route.server
  end
  -- No session is selected on the viewing Mac. The tunnel belongs to the
  -- remote session, just like a native rex -S HOST forward command.
  local request = rex.json.encode({ action = "activity_forward", args = {
    client = route.id, server = route.server, session = rex.session_id, port = port, target = target,
  } })
  return { cli, "-S", route.client, "api", "call", "client.action", request }
end

-- Accept a TCP endpoint from a listener scan, never a socket path, URL,
-- extra forward or command-line option.
local function tcp_target(target)
  local address, port = target:match("^(%d+%.%d+%.%d+%.%d+):(%d+)$")
  if not address then address, port = target:match("^%[([%x.:]+)%]:(%d+)$") end
  return address and tonumber(port) > 0 and tonumber(port) <= 65535
end

function M.listen(rex, args)
  if not args.session:match("^session:[%w%-]+$") or not tcp_target(args.target)
    or args.port < 0 or args.port > 65535 then
    return { error = "Invalid TCP mapping" }
  end
  if not app_label(rex.call("client.list", {}), args.client) then
    return { error = "Viewing Mac changed. Reopen Activity" }
  end
  if not known_host(rex, args.server) then return { error = "Unknown Rex host " .. args.server } end

  -- --url-only reports the actual bound port (including auto) without
  -- opening a browser. The native forward outlives this action and sidebar.
  local output = ""
  local job, err = rex.exec.start({ cli, "-S", args.server, "forward", "open", "-s", args.session,
    "--url-only", "--bind", "127.0.0.1", "--port", tostring(args.port), args.target },
    { detach = true, stdout = function(chunk) output = output .. chunk end })
  if not job then return { error = tostring(err) } end
  for _ = 1, 80 do
    local result, why = job:wait(0.1)
    if result then return { error = (result.stderr or ""):match("[^\n]+") or "Forward ended" } end
    if why ~= "timeout" then break end
    local port = output:match("^http://[^/]+:(%d+)[/\r\n]")
    if port then return { port = tonumber(port) } end
  end
  job:kill()
  return { error = "Rex did not confirm the local port" }
end

return M
