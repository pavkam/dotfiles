-- Standalone entry point used by Rex actions, viewers, and SSH authorities.
local root = arg[0]:match("^(.*)/") or "."
package.path = root .. "/?.lua;" .. package.path
local system = require("tasks_system")
local json = require("json")
local repository = require("repository")
local transport = require("transport")

local function object()
  local request=json.decode(io.read("*a"))
  assert(type(request)=="table" and request~=json.null and not json.is_array(request),"Expected a JSON object")
  return request
end

local function local_request(block, agent, request, pane)
  local path=repository.board(request.repository or request.directory)
  request.repository,request.directory=nil,nil
  local op=request.op
  local waiting=op=="wait"
  local polling=op=="screen" or op=="revision"
  local seconds=request.timeout
  if waiting or polling then
    if seconds==nil then seconds=waiting and 15 or 0 end
    assert(math.type(seconds)=="integer" and seconds>=0 and seconds<=60,"timeout must be 0 through 60 seconds")
    request.timeout=nil
    if waiting then request.op="inbox" end
  end
  local engine,files,reminders=require("engine"),require("files"),require("reminders")
  local function read()
    return files.transaction(path,engine.is_write(request.op),function(db)
      return engine.new(db,block,agent,pane):run(request)
    end)
  end
  if waiting or polling then reminders.ensure_clock(path,false) end
  local function stamp() return system.read(path.."/.board.json") end
  local deadline=os.time()+(type(seconds)=="number" and seconds or 0)
  local previous=(waiting or polling) and seconds>0 and stamp()
  local pause=0.15
  -- A poll that carries the digest of the board it last saw skips the first
  -- full read while the board is unchanged; a change or the deadline reads.
  local seen=request.stamp
  request.stamp=nil
  local unchanged=polling and seconds>0 and request.since~=nil and type(seen)=="string"
    and seen==system.file_digest(path.."/.board.json")
  local result=unchanged and {revision=request.since,watch_revision=request.since_watch} or read()
  if (waiting or (polling and request.since~=nil)) and seconds>0 then
    while (waiting and result.count==0) or (polling and result.revision==request.since
        and (op=="revision" or (result.watch_revision or 0)==(request.since_watch or 0))) do
      if os.time()>=deadline then result=read(); break end
      -- Wait cheaply: block on the board directory (at most 5 s, so a change in
      -- the moment before the watch starts is still seen soon), else back off
      -- from 0.15 s to 1 s while nothing changes.
      if not system.wait_change(path,math.min(5,deadline-os.time())) then
        system.sleep(pause)
        pause=math.min(1,pause*2)
      end
      local current=stamp()
      if current~=previous then
        previous=current
        result=read()
        pause=0.15
      end
    end
  end
  if waiting then result.timed_out=result.count==0 end
  if polling and seconds>0 then result.stamp=system.file_digest(path.."/.board.json") end
  if not (waiting or polling) then
    reminders.ensure_clock(path,op=="remind" or op=="cancel_reminder" or op=="delete")
  end
  return result
end

system.cli(function()
  local mode=arg[1]
  if mode=="--digest" then return {digest=require("sha256").sum(assert(arg[2]))} end
  if mode=="--resolve" then
    local board,cwd,explicit=arg[2],arg[3],arg[4]
    if explicit=="" then explicit=nil end
    local target
    if board=="local" then target=repository.root(explicit or cwd)
    else
      local _,_,_,binding=transport.route(board)
      target=explicit or binding or repository.portable(cwd)
    end
    return {repository=target,key=require("sha256").sum(target):sub(1,24)}
  end
  if mode=="--stdio" then
    local version=transport.protocol
    local ok,result=pcall(function()
      local e=object()
      if e.protocol==1 then version=1 end
      if e.protocol==transport.master_protocol then version=transport.master_protocol end
      return transport.receive(e,local_request)
    end)
    if ok then return {protocol=version,result=result} end
    return {protocol=version,error=tostring(result)}
  end
  if mode=="--peer" then return require("peer")(arg[2],arg[3],arg[4] or "codex",object()) end
  if mode=="--project" then return require("project").setup(arg[2],object()) end
  if mode=="--participant" then return require("project").participant(object()) end
  local request=object()
  local board,pane=request.board or "local",request.pane_name or ""
  request.board,request.pane_name=nil,nil
  local block,agent,viewer=arg[1] or "",arg[2] or "",arg[3]=="--viewer"
  if board~="local" then return transport.forward(board,block,agent,request,viewer,pane) end
  if type(request.repository)=="table" then
    return transport.forward_pane(request.repository,block,agent,request,viewer,pane)
  end
  if viewer and agent:match(" %(board%)$") and not request.repository and not request.directory and system.block(block) then
    local data=system.run({"rex","do","-b",block,"com.superlogical.terminal.list_dir","limit=1","--json"})
    local listing=data and json.decode(data)
    assert(listing and listing.status=="ok" and listing.path,"Reopen the Tasks pane from its directory")
    request.directory=listing.path
  end
  -- With a master host (REX_TASKS_MASTER, the private config or discovery),
  -- every host but the master uses the master's board for this repository.
  -- Unreachable: reads come from this checkout's copy, marked read-only, and
  -- writes fail before anything changes.
  local master=transport.master()
  if master and not transport.is_master(master) then
    local identity=repository.identity(request.repository or request.directory)
    if identity.key:sub(1,5)~="path:" then
      local copy={}
      for key,value in pairs(request) do copy[key]=value end
      local routed,problem=transport.forward_master(master,identity,block,agent,copy,viewer,pane)
      -- A discovered master may have moved: probe again once before going read-only.
      if not routed and master.via=="hosts" then
        local found,discovery=pcall(require,"discovery")
        local again=found and discovery.reprobe and discovery.reprobe() or nil
        if again and again.dest=="self" then master=nil
        elseif again then
          master,copy=again,{}
          for key,value in pairs(request) do copy[key]=value end
          routed,problem=transport.forward_master(master,identity,block,agent,copy,viewer,pane)
        end
      end
      if routed then return routed end
      if master then
        assert(not require("engine").is_write(request.op),
          "Board on "..master.label.." is unreachable; nothing was changed. "..(problem or ""))
        request.timeout=nil
        local result=local_request(block,agent,request,pane)
        result.read_only=true
        if viewer then
          result.route={origin=transport.hostname(),host=master.label,master=master.label,read_only=true,
            last_sync=transport.last_sync(identity.key)}
        end
        return result
      end
    end
  end
  local result=local_request(block,agent,request,pane)
  if viewer then result.route={origin=transport.hostname()} end
  return result
end)
