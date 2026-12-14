local json = require("json")
local system = require("tasks_system")
local repository = require("repository")
local transport = require("transport")

local M = {}

local function rex(args)
  table.insert(args,1,"rex")
  args[#args+1]="--json"
  return json.decode(assert(system.run(args)))
end

local function inspect(a)
  local installed=false
  for _,v in ipairs(rex({"actions"}).actions) do if v.name=="task_tracker" then installed=true end end
  assert(installed,"Install Rex Tasks and reload Rex config on this host")
  local info={instance=rex({"whoami"}).instance_id,projects=json.array(),repository=json.null}
  local ok, root=pcall(repository.root,a.repository)
  if not ok then return info end
  info.repository=root
  require("files").transaction(root.."/.tasks",false,function(db)
    for id,row in pairs(db.items) do
      if row.kind=="project" and row.deleted==0 and row.title==a.title then info.projects[#info.projects+1]=id end
    end
  end)
  return info
end

local function connect_board(a)
  local config=transport.settings(a.origin)
  local target=config.boards[a.board] or config.boards[a.fallback_board] or a.dest
  if not a.save then
    assert(transport.identity(target,config).instance_id==a.instance,a.board.." reaches a different Rex server")
    return {target=target,origin=config.origin}
  end
  local path=transport.config_path()
  assert(system.run({"mkdir","-p","-m","700",path:match("^(.*)/")}))
  return system.lock(path:gsub("%.json$",".lock"),function()
    config=transport.settings(a.origin)
    assert(config.origin==a.origin,"Worker identity changed during setup")
    assert(not config.boards[a.board] or config.boards[a.board]==a.dest,"Board changed during setup")
    config.repositories=config.repositories or {}
    assert(not config.repositories[a.board] or config.repositories[a.board]==a.repository,"Board already targets another repository")
    if config.boards[a.board]~=a.dest or config.repositories[a.board]~=a.repository then
      assert(not os.execute("test -L "..system.quote(path)),"Cannot automatically edit a symlinked task-boards.json")
      config.boards[a.board],config.repositories[a.board]=a.dest,a.repository
      system.atomic(path,json.encode(config,true).."\n")
    end
    return {origin=config.origin}
  end)
end

local function start(a)
  assert(system.block(a.block),"Expected the coordinator's full Rex block ID")
  return require("files").transaction(repository.board(a.repository),true,function(db)
    local t=require("engine").new(db,a.block.."@"..transport.alias(a.origin),a.agent,a.pane_name)
    local existing=t:rows("project",{title=a.title})
    assert(#existing<=1,"Several projects have this title. Choose a unique title")
    local p,lanes=nil,{}
    local coordination=require("coordination")
    if existing[1] then
      p=existing[1].id
      for _,r in ipairs(t:rows("lane",{parent=p})) do lanes[r.title]=r.id end
      for _,name in ipairs(a.hosts) do assert(lanes[name],"Project already exists with different lanes") end
      coordination.set_watch(t,p,true)
    else
      p=t:create({kind="project",title=a.title,description=a.description,icon="⇄"}).id
      coordination.run(t,"coordinate",{id=p})
      for _,name in ipairs(a.hosts) do lanes[name]=t:create({kind="lane",parent=p,title=name}).id end
    end
    return {id=p,created=not existing[1],lanes=lanes,coordinator=coordination.coordinator(t,p)}
  end)
end

function M.participant(a)
  local op=({inspect=inspect,route=connect_board,start=start})[a.op]
  assert(op,"Unknown participant operation")
  return op(a)
end

local function resolve(a)
  local hosts,names,used={},{},{}
  for raw in (a.hosts..","):gmatch("(.-),") do
    local name=raw:match("^%s*(.-)%s*$"):lower()
    if name~="local" then
      local match
      for _,entry in ipairs(a.inventory) do
        entry=entry.host or entry
        if entry.label:lower()==name then assert(not match,"Ambiguous Rex host");match=entry end
      end
      assert(match,"Expected one saved Rex host named "..raw..". Check rex hosts list")
      local dest
      for _,address in ipairs(match.endpoints) do dest=address:match("^ssh://(.+)$");if dest then break end end
      assert(dest,match.label.." needs an SSH endpoint in Rex")
      if not hosts[match.label] then
        assert(not used[dest] and match.label~="Coordinator","Choose distinct worker hosts")
        used[dest],hosts[match.label]=true,transport.alias(dest)
        names[#names+1]=match.label
      end
    end
  end
  assert(#names>0,"Specify at least one remote Rex host")
  return hosts,names
end

function M.setup(block,a)
  assert(system.block(block),"Start the project from a Rex pane")
  assert(type(a.title)=="string" and a.title:find("%S") and not a.title:find("[%c]"),"A single-line project title is required")
  a.title=a.title:match("^%s*(.-)%s*$")
  local hosts,names=resolve(a)
  local dir=a.repository or repository.portable(a.directory)
  local info,seen,candidates,existing={}, {[a.instance]=true},{},{}
  for _,name in ipairs(names) do
    local r=transport.participant(hosts[name],{op="inspect",title=a.title,repository=dir})
    info[name]=r
    assert(r.instance and not seen[r.instance],"Each participant must be a different Rex server")
    seen[r.instance]=true
    if r.repository~=json.null and r.repository then candidates[#candidates+1]=name end
    if #r.projects>0 then existing[#existing+1]=name end
  end
  assert(#existing<=1,"This title already exists on multiple hosts")
  assert(#candidates>0,"No participant has a directory at "..dir)
  table.sort(candidates,function(x,y) return x:lower()<y:lower() end)
  local issues={}
  for _,hub in ipairs(#existing>0 and existing or candidates) do
    local target=info[hub]
    local base=hub:lower():gsub("[^a-z0-9_.%-]+","-"):gsub("^[-.]+",""):gsub("[-.]+$","")
    assert(base~="" and base~="local","Choose a short Rex label for "..hub)
    local board=base:sub(1,115).."-"..require("sha256").sum(target.repository):sub(1,12)
    local participants={"Coordinator",table.unpack(names)}
    local routes={}
    local function route(name,save)
      local previous=routes[name]
      local args={op="route",board=board,dest=save and previous.target or hosts[hub],
        origin=save and previous.origin or hosts[name],instance=target.instance,save=save,
        repository=target.repository,fallback_board=base}
      if name=="Coordinator" then return connect_board(args) end
      return transport.participant(hosts[name],args)
    end
    local ok,err=pcall(function()
      local origins={}
      for _,name in ipairs(participants) do
        if name~=hub then
          routes[name]=route(name,false)
          local origin=routes[name].origin
          assert(not origins[origin],"Worker origin names must be distinct")
          origins[origin]=true
        end
      end
    end)
    if ok then
      for _,name in ipairs(participants) do if name~=hub then route(name,true) end end
      local out=transport.participant(hosts[hub],{op="start",title=a.title,description=a.description or "",
        repository=target.repository,hosts=participants,block=block,origin=routes.Coordinator.origin,
        agent=a.agent or "Coordinator",pane_name=a.pane_name or ""})
      out.board,out.authority,out.title,out.participants=board,hub,a.title,json.array()
      for _,name in ipairs(participants) do
        local row={host=name=="Coordinator" and "local" or name,board=name==hub and "local" or board,
          project=out.id,lane=out.lanes[name]}
        if name==hub then row.repository=target.repository end
        if name~="Coordinator" then
          row.handoff=("Use Rex Tasks from your own pane on %s. Include board=%s on every task_tracker call.%s "..
            "Run op=watch id=%d since=0, then op=claim project=%d lane=%d. Post evidence and update the claimed task.")
            :format(name,row.board,row.repository and (" Start in directory "..row.repository..".") or "",out.id,out.id,row.lane)
        end
        out.participants[#out.participants+1]=row
      end
      return out
    end
    issues[#issues+1]=hub..": "..tostring(err)
  end
  error("No shared board reachable by all participants. "..table.concat(issues," / "),0)
end

return M
