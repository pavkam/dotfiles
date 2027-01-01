local ui = ...

-- Which machine a work pane is on. A local Rex terminal running plain ssh
-- still reports the local shell's directory through list_dir, so the resolver
-- reads the pane's process chain, the ssh argv and the remote shell's OSC 7 or
-- title instead. It runs in the viewer, on the terminal's Rex host.
local host = {}
ui.host = host

local terminal = "com.superlogical.terminal"
local clients = { ssh = "ssh", autossh = "ssh", ["mosh-client"] = "mosh", mosh = "mosh", et = "et" }
local shells = { sh = true, bash = true, zsh = true, fish = true, dash = true, nu = true, pwsh = true, ksh = true }

-- OpenSSH's getopt string. Options followed by ":" take a value.
local ssh_options = "46AaCfGgKkMNnqsTtVvXxYyB:b:c:D:E:e:F:I:i:J:L:l:m:O:o:P:p:Q:R:S:W:w:"
local takes_value, known = {}, {}
for letter, colon in ssh_options:gmatch("(%w)(:?)") do
  known[letter] = true
  takes_value[letter] = colon == ":"
end
-- Options that change what a session does rather than how it connects.
local dropped = { t = true, T = true, N = true, f = true, n = true, s = true, G = true, V = true, v = true,
  M = true, X = true, Y = true, L = true, R = true, D = true, W = true, O = true, Q = true, E = true,
  e = true, w = true }

local function split_dest(dest)
  local user, rest = nil, dest
  local scheme = rest:match("^ssh://(.*)$")
  if scheme then rest = scheme:gsub("/.*$", "") end
  local at = rest:match("^.*()@")
  if at then user, rest = rest:sub(1, at - 1), rest:sub(at + 1) end
  local name, port = rest:match("^%[([^%]]+)%]:?(%d*)$")
  if not name then
    if scheme then name, port = rest:match("^([^:]+):?(%d*)$") end
    name = name or rest
  end
  return user, name, tonumber(port ~= "" and port or nil)
end

-- Parses an ssh command line. Returns nil for "ssh -V" and other argv without
-- a destination. opts holds the connection options to replay, in order.
function host.parse_ssh_argv(argv)
  local opts, index, dest, parsed = {}, 2, nil, { user = nil, port = nil, config = nil, jump = nil }
  local values = {}
  while index <= #argv do
    local word = argv[index]
    if dest == nil and word == "--" then
      dest = argv[index + 1]
      index = index + 2
      break
    elseif word:sub(1, 1) == "-" and #word > 1 then
      local at = 2
      while at <= #word do
        local letter = word:sub(at, at)
        if not known[letter] then return nil end
        if takes_value[letter] then
          local value = word:sub(at + 1)
          if value == "" then
            index = index + 1
            value = argv[index]
            if value == nil then return nil end
          end
          values[#values + 1] = { letter, value }
          if not dropped[letter] then
            opts[#opts + 1] = "-" .. letter
            opts[#opts + 1] = value
          end
          break
        end
        values[#values + 1] = { letter }
        if not dropped[letter] then opts[#opts + 1] = "-" .. letter end
        at = at + 1
      end
      index = index + 1
    elseif dest == nil then
      dest = word
      index = index + 1
    else
      break
    end
  end
  if not dest or dest == "" then return nil end
  local command = {}
  for i = index, #argv do command[#command + 1] = argv[i] end
  local user, name, port = split_dest(dest)
  for _, pair in ipairs(values) do
    local letter, value = pair[1], pair[2]
    if letter == "l" then user = user or value
    elseif letter == "p" then port = port or tonumber(value)
    elseif letter == "F" then parsed.config = value
    elseif letter == "J" then parsed.jump = value
    elseif letter == "o" then
      local key, rest = value:match("^%s*(%a+)%s*[=%s]%s*(.-)%s*$")
      key = key and key:lower()
      if key == "user" then user = user or rest
      elseif key == "port" then port = port or tonumber(rest)
      elseif key == "proxyjump" then parsed.jump = parsed.jump or rest end
    end
  end
  parsed.user, parsed.port, parsed.host, parsed.dest = user, port, name, dest
  parsed.argv, parsed.command = opts, command
  return parsed
end

-- Client argv as a list of ssh words: unwraps autossh and "kitten ssh".
local function client_argv(name, argv)
  if name == "kitten" or name == "kitty" then
    if argv[2] ~= "ssh" then return nil end
    local words = { "ssh" }
    for i = 3, #argv do words[#words + 1] = argv[i] end
    return words
  elseif name == "autossh" then
    local words, i = { "ssh" }, 2
    while i <= #argv do
      if argv[i] == "-M" then i = i + 1
      elseif not argv[i]:match("^%-M%d") then words[#words + 1] = argv[i] end
      i = i + 1
    end
    return words
  end
  return argv
end

-- Parses "ssh -G" output into lowercase keys. Repeated keys such as
-- identityfile become lists under the same key with an "s" suffix.
function host.parse_ssh_config(text)
  local config = {}
  for line in (text or ""):gmatch("[^\n]+") do
    local key, value = line:match("^(%S+)%s+(.-)%s*$")
    if key then
      key = key:lower()
      if config[key] == nil then config[key] = value end
      local list = config[key .. "s"]
      if type(list) ~= "table" then list = {} config[key .. "s"] = list end
      list[#list + 1] = value
    end
  end
  return config
end

local function unescape(text)
  return (text:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end))
end

-- "file://host/path" from OSC 7 to host, path. Percent escapes are decoded.
function host.parse_uri(uri)
  if type(uri) ~= "string" then return nil end
  local authority, path = uri:match("^file://([^/]*)(/.*)$")
  if not authority then return nil end
  return unescape(authority), unescape(path)
end

-- "user@host: path", "user@host:path" or "host:path" from a shell title.
function host.parse_title(title)
  if type(title) ~= "string" then return nil end
  local user, name, path = title:match("^%s*([%w._-]+)@([%w._-]+):%s*([~/].-)%s*$")
  if not user then
    name, path = title:match("^%s*([%w._-]+):%s*([~/].-)%s*$")
  end
  if not name then return nil end
  return user, name, path
end

-- Reads a process's argv. Linux reads /proc, other systems ask ps (which
-- cannot preserve spaces inside arguments).
function host.read_argv(rex_host, pid)
  local file = io and io.open and io.open("/proc/" .. tonumber(pid) .. "/cmdline", "rb")
  if file then
    local raw = file:read("*a") or ""
    file:close()
    local argv = {}
    for word in raw:gmatch("([^%z]*)%z") do argv[#argv + 1] = word end
    if #argv > 0 then return argv end
  end
  local result = rex_host.exec and rex_host.exec({ "ps", "-ww", "-o", "args=", "-p", tostring(pid) }, { timeout = 2 })
  if not result or not result.ok then return nil end
  local argv = {}
  for word in result.stdout:gmatch("%S+") do argv[#argv + 1] = word end
  return #argv > 0 and argv or nil
end

local resolved = {}
-- Resolves hostname, user, port and controlpath through the pane's own options.
-- fresh asks ssh again instead of trusting an earlier answer.
function host.resolve(rex_host, parsed, fresh)
  local key = table.concat(parsed.argv, "\0") .. "\0" .. parsed.dest
  if not fresh and resolved[key] ~= nil then return resolved[key] or nil end
  local argv = { "ssh", "-G" }
  for _, word in ipairs(parsed.argv) do argv[#argv + 1] = word end
  argv[#argv + 1] = "--"
  argv[#argv + 1] = parsed.dest
  local result = rex_host.exec and rex_host.exec(argv, { timeout = 3 })
  local config = result and result.ok and host.parse_ssh_config(result.stdout) or nil
  -- A fresh lookup that fails says nothing about the earlier answer.
  if config or not fresh then resolved[key] = config or false end
  return config
end

local function call(rex_host, method, block)
  local ok, result = pcall(rex_host.block.call, terminal, method, { block_id = block })
  if ok then return result end
end

local function client_of(process)
  local chain = { process.foreground }
  for _, item in ipairs(process.ancestors or {}) do chain[#chain + 1] = item end
  local found
  for _, item in ipairs(chain) do
    local name = item and item.name
    if name and (clients[name] or name == "kitten" or name == "kitty") then found = item end
  end
  return found
end

local function cwd_from(rex_host, block, pid, kind)
  local pwd = call(rex_host, "pwd", block)
  local owner = pwd and pwd.owner or {}
  if pwd and pwd.pwd and (owner.pid == pid or (kind == "ssh" and clients[owner.name or ""])) then
    local _, path = host.parse_uri(pwd.pwd)
    if path then return path, "osc7", pwd end
  end
  return nil, nil, pwd
end

-- This machine's short host name, once it is known. A failure is never kept in its place.
local machine
local function read_name(exec)
  local result = exec and exec({ "hostname" }, { timeout = 2 })
  machine = result and result.ok and result.stdout:match("^([^.%s]+)") or machine
  if machine then return machine end
  return nil, "This machine did not say its name"
end
-- The name for code that can wait, such as a script or a fetch. After a failure
-- it is "Rex host" for half a minute, since a lookup of a pane asks every second.
local retry_at = 0
function host.local_name(rex_host)
  if not machine and os.clock() >= retry_at and not read_name(rex_host and rex_host.exec) then
    retry_at = os.clock() + 30
  end
  return machine or "Rex host"
end

-- The same name for a badge, "Rex host" until it is known. A frame asks for it
-- with a query, and nothing else that shows a place ever waits for it.
local function shown_name()
  if not machine and ui.drawing then
    ui.query{ key = { "ui.host", "name" }, stale = math.huge, recover = 5, pulse = false, refresh = false,
      fetch = read_name }
  end
  return machine or "Rex host"
end

-- The name of this machine for text in a frame, nil until it is known. On Linux a
-- file tells it at once. On a Mac a query asks after the frame, so call it in
-- every frame.
function host.machine_name()
  local from_file = ui.here():known_hostname()
  if not from_file then shown_name() end
  return from_file or machine
end

local function local_place(rex_host, block, process, evidence)
  local fg = process.foreground or process.child or {}
  local pwd = call(rex_host, "pwd", block)
  local _, path = host.parse_uri(pwd and pwd.pwd)
  local source = path and "osc7"
  evidence.pwd = pwd
  if not path then path, source = fg.cwd, fg.cwd and "process" end
  -- Lists the whole directory only to name it, so ask last.
  if not path then
    local listing = call(rex_host, "list_dir", block)
    path, source = listing and listing.path, listing and "list_dir"
  end
  local place = { kind = "local", id = "local", label = "Local", cwd = path, cwd_source = source,
    home = process.home, fg_pid = fg.pid, evidence = evidence }
  -- A viewer bundled onto another Rex host names that host.
  if ui.remote then place.rex, place.label, place.id = true, host.local_name(rex_host), "rex" end
  return place
end


-- Layers inside a session: sudo/su, containers and a second ssh -----------------

local function basename(word) return (word or ""):match("([^/]+)$") or word end

-- "sudo [-u user] [-i|-s] …" and "su [-|-l] [user]" to the target user.
function host.parse_sudo(argv)
  local name = basename(argv[1])
  if name == "sudo" or name == "doas" then
    local user, i = nil, 2
    while i <= #argv do
      local word = argv[i]
      if word == "-u" then user = argv[i + 1] i = i + 1
      elseif word:match("^%-u.") then user = word:sub(3)
      elseif word:match("^%-%-user=") then user = word:match("=(.*)$")
      elseif word == "--" or word:sub(1, 1) ~= "-" then break end
      i = i + 1
    end
    return user or "root"
  elseif name == "su" then
    local i = 2
    while i <= #argv do
      local word = argv[i]
      if word == "-c" or word == "-s" or word == "--command" or word == "--shell" then i = i + 1
      elseif word ~= "-" and word:sub(1, 1) ~= "-" then return word end
      i = i + 1
    end
    return "root"
  end
end

local engines = { docker = true, podman = true, nerdctl = true }
local engine_values = { e = true, u = true, w = true, env = true, ["env-file"] = true, user = true,
  workdir = true, ["detach-keys"] = true }
-- "docker|podman exec [options] CONTAINER [command]" to the container.
function host.parse_container(argv)
  local engine = basename(argv[1])
  if not engines[engine] then return nil end
  local i = 2
  while i <= #argv and argv[i]:sub(1, 1) == "-" do
    if argv[i] == "--context" or argv[i] == "--host" or argv[i] == "--config" or argv[i] == "-H" or argv[i] == "-c" then i = i + 1 end
    i = i + 1
  end
  if argv[i] ~= "exec" then return nil end
  local result = { engine = engine }
  i = i + 1
  while i <= #argv do
    local word = argv[i]
    if word == "--" then i = i + 1 break end
    if word:sub(1, 1) ~= "-" or word == "-" then break end
    local key, value
    if word:sub(1, 2) == "--" then
      key, value = word:match("^%-%-([%w-]+)=(.*)$")
      key = key or word:sub(3)
      if not value and engine_values[key] then value = argv[i + 1] i = i + 1 end
    else
      -- Short flags bundle (-it); a value option takes the rest or the next word.
      for at = 2, #word do
        local letter = word:sub(at, at)
        if engine_values[letter] then
          key, value = letter, word:sub(at + 1)
          if value == "" then value = argv[i + 1] i = i + 1 end
          break
        end
      end
    end
    if key == "u" or key == "user" then result.user = value
    elseif key == "w" or key == "workdir" then result.workdir = value end
    i = i + 1
  end
  result.name = argv[i]
  if not result.name then return nil end
  return result
end

-- The interactive layer an argv starts, or nil: kind "ssh", "container" or "sudo".
function host.layer(argv)
  if not argv or not argv[1] then return nil end
  local name = basename(argv[1])
  if name == "ssh" then
    local parsed = host.parse_ssh_argv(argv)
    if parsed and #parsed.command == 0 then
      return { kind = "ssh", argv = parsed.argv, dest = parsed.dest, label = parsed.host, user = parsed.user }
    end
  elseif engines[name] then
    local container = host.parse_container(argv)
    if container then
      container.kind, container.label = "container", container.name
      return container
    end
  else
    local user = host.parse_sudo(argv)
    if user then return { kind = "sudo", user = user } end
  end
end

-- The backend's host module (dot.backend) reads sockets and processes:
-- /proc on Linux, lsof on macOS. Loaded on first use.
local function backend() return require("dot.backend") end

-- The outermost layer in "host session" output, or nil.
function host.parse_session(text)
  local records, by_pid = {}, {}
  local sessions = tonumber((text or ""):match("S (%d+)\1"))
  for record in (text or ""):gmatch("([^\1]+)\1") do
    local pid, ppid, rest = record:match("^(%d+) (%d+)%z(.*)$")
    if pid then
      local argv = {}
      for word in rest:gmatch("([^%z]*)%z") do argv[#argv + 1] = word end
      local item = { pid = tonumber(pid), ppid = tonumber(ppid), layer = host.layer(argv) }
      if item.layer then
        records[#records + 1] = item
        by_pid[item.pid] = item
      end
    end
  end
  table.sort(records, function(a, b) return a.pid < b.pid end)
  for _, item in ipairs(records) do
    if not by_pid[item.ppid] then return item.layer, sessions end
  end
  return nil, sessions
end

-- A layer started inside an ssh place's remote session (nested ssh, sudo or a
-- container), read over the place's own connection. false when there is
-- none; nil and a reason when it cannot tell.
-- The TCP port of the pane's ssh client, or of its ControlMaster when the
-- client is a mux client (then shared = true: the connection may carry other
-- panes' sessions). Remote shells see it in SSH_CONNECTION. nil when unknown.
function host.client_port(rex_host, place)
  rex_host = rex_host or rex
  if not place or not place.ssh or not place.fg_pid or not rex_host.exec then return nil end
  local function port_of(pid)
    local found = backend().run({ exec = rex_host.exec }, "host", { "client-port", tostring(pid) }, { timeout = 2 })
    return tonumber((found and found.ok and found.stdout or ""):match("^(%d+)"))
  end
  local port = port_of(place.fg_pid)
  if port then return port, false end
  -- A ControlMaster client talks to its master over a Unix socket. The
  -- master holds the TCP connection, possibly for several panes.
  local check = { "ssh" }
  for _, word in ipairs(place.ssh.argv or {}) do check[#check + 1] = word end
  for _, word in ipairs({ "-oBatchMode=yes", "-O", "check", "--", place.ssh.dest }) do check[#check + 1] = word end
  local result = rex_host.exec(check, { timeout = 2 })
  local text = result and ((result.stdout or "") .. (result.stderr or "")) or ""
  local master = tonumber(text:match("pid=(%d+)"))
  port = master and port_of(master)
  if port then return port, true end
end

function host.discover(rex_host, place)
  if not place.ssh or not rex_host.exec then return nil, "unsupported" end
  local port, shared = host.client_port(rex_host, place)
  if not port then return nil, "no-port" end
  local where = { kind = "ssh", ssh = place.ssh, id = "ssh:" .. tostring(place.ssh.dest) .. ":" .. tostring(place.ssh.port or "") }
  local target = backend().through({ host = host, where = where }, rex_host.exec)
  local result = backend().run(target, "host", { "session", tostring(port) }, { timeout = 4 })
  if not result or not result.ok then return nil, "remote" end
  local layer, sessions = host.parse_session(result.stdout)
  -- Several panes share this master: a layer may belong to another pane.
  if shared and layer and (sessions or 0) > 1 then return nil, "shared" end
  return layer or false
end

host.discover_interval = 10
local hostnames = {}
-- The first hop's short host name, read once per machine over the connection.
function host.remote_hostname(rex_host, place)
  if hostnames[place.id] ~= nil then return hostnames[place.id] or nil end
  local command = rex_host.exec and host.command({ kind = "ssh", ssh = place.ssh }, { "hostname" },
    { exec = rex_host.exec })
  local result = command and rex_host.exec(command, { timeout = 3 })
  local name = result and result.ok and result.stdout:match("^([^.%s]+)")
  hostnames[place.id] = name or false
  return name
end

-- Adds a discovered or local layer to a place.
function host.apply_layer(place, layer)
  if not layer then return place end
  if layer.kind == "sudo" then
    place.login_user = place.login_user or place.user
    place.user = layer.user
    place.privileged = true
    return place
  end
  place.via = place.via or {}
  place.via[#place.via + 1] = layer
  place.chain = (place.chain or place.label or "?") .. " " .. ui.glyphs.chevron_right:pad() .. (layer.label or "?")
  if layer.kind == "container" then place.kind = "container" end
  place.label = layer.label or place.label
  if layer.kind == "container" then place.cwd, place.cwd_source = layer.workdir, layer.workdir and "exec" or "home" end
  place.id = (place.id or place.kind) .. ">" .. layer.kind .. ":" .. (layer.user and layer.user .. "@" or "") .. (layer.label or "?")
  return place
end

-- where = ui.host.where(rex, work_block [, previous])
-- kind is "local", "ssh" or "unreachable". For ssh: label (the destination as
-- typed), user, hostname, port, cwd (remote, nil when unknown: use the remote
-- home), cwd_source ("osc7", "title" or "home"), ssh = { argv, dest } to replay
-- the pane's connection options (nil for mosh and et), fg_pid and evidence.
function host.where(rex_host, block, previous, opts)
  opts = opts or {}
  rex_host = rex_host or rex
  if not block then return { kind = "unreachable", id = "unreachable", label = "No pane", reason = "no work pane" } end
  local process = call(rex_host, "process", block)
  if not process or not (process.foreground or process.child) then
    return { kind = "unreachable", id = "unreachable", label = "Pane closed", reason = "the work pane is gone" }
  end
  local evidence = { process = process }
  local fg = process.foreground or process.child
  local client = client_of(process)
  local title
  local at_prompt = shells[fg.name or ""] and fg.pid == (process.child or fg).pid
  if not client and not at_prompt then
    -- A wrapper such as "sh -c 'ssh …'" leads the foreground group. The ssh
    -- client still owns the title it relays from the remote shell.
    title = call(rex_host, "title", block)
    local owner = title and title.owner
    if owner and owner.pid and clients[owner.name or ""] then client = { pid = owner.pid, name = owner.name } end
  end
  -- A launcher or follower only needs to distinguish connections. Read Rex
  -- metadata without running ps, ssh -G, hostname or remote layer discovery.
  if opts.peek and (not client or (clients[client.name] and clients[client.name] ~= "ssh")) then
    return { kind = "local", id = "local", label = "Local", cwd = fg.cwd, local_cwd = fg.cwd }
  end
  if not client then
    local place = local_place(rex_host, block, process, evidence)
    if at_prompt then return place end
    -- Local sudo, su or docker exec in the foreground chain, outermost first.
    local chain = {}
    for _, item in ipairs(process.ancestors or {}) do table.insert(chain, 1, item) end
    chain[#chain + 1] = fg
    for _, item in ipairs(chain) do
      local name = item and item.name or ""
      if engines[name] or name == "sudo" or name == "su" or name == "doas" then
        local layer = host.layer(host.read_argv(rex_host, item.pid))
        if layer and layer.kind ~= "ssh" then host.apply_layer(place, layer) end
      end
    end
    return place
  end

  local place
  if opts.peek then
    place = { kind = "ssh", fg_pid = client.pid, id = "ssh-pid:" .. client.pid, local_cwd = fg.cwd }
  elseif previous and previous.base and previous.fg_pid == client.pid then
    place = {}
    for key, value in pairs(previous.base) do place[key] = value end
  else
    local kind = clients[client.name] or "ssh"
    local argv = host.read_argv(rex_host, client.pid)
    local parsed = argv and host.parse_ssh_argv(client_argv(client.name, argv) or {})
    place = { kind = "ssh", fg_pid = client.pid, client = client.name }
    if parsed and kind == "ssh" then
      local config = host.resolve(rex_host, parsed, opts.fresh) or {}
      place.user = config.user or parsed.user
      place.hostname = config.hostname or parsed.host
      place.port = tonumber(config.port) or parsed.port or 22
      place.controlpath = config.controlpath ~= "none" and config.controlpath or nil
      place.jump = parsed.jump or (config.proxyjump ~= "none" and config.proxyjump or nil)
      place.ssh = { argv = parsed.argv, dest = parsed.dest }
      place.label = parsed.host
    elseif parsed then
      place.label, place.user = parsed.host, parsed.user
    end
    place.id = "ssh:" .. (place.user and place.user .. "@" or "") .. (place.hostname or place.label or "?")
      .. (place.port and place.port ~= 22 and ":" .. place.port or "")
  end
  place.home = nil
  local cwd, source, pwd = cwd_from(rex_host, block, client.pid, "ssh")
  evidence.pwd = pwd
  title = title or call(rex_host, "title", block)
  local owner = title and title.owner or {}
  local title_user, title_host
  if owner.pid == client.pid or clients[owner.name or ""] then
    local user, name, path = host.parse_title(title.title)
    if path and not cwd then cwd, source = path, "title" end
    title_user, title_host = user, name
    place.label = place.label or name
    place.user = place.user or user
  end
  evidence.title = title
  place.label = place.label or "SSH"
  if opts.peek then
    place.cwd, place.cwd_source = cwd, source
    return place
  end
  place.base = {}
  for key, value in pairs(place) do if key ~= "base" then place.base[key] = value end end

  -- Layers inside the session change without a new client: rediscover them
  -- when the relayed title changes.
  -- Discovery costs a remote process scan (0.3-2 s on a busy host), so a
  -- changed directory rediscovers at most every host.discover_interval
  -- seconds; a changed title host or user rediscovers at once.
  local layers, confidence, discovered_at
  local text, now = title and title.title, os.time()
  local same = previous and previous.base and previous.fg_pid == client.pid
  local identity = (title_user or "") .. "@" .. (title_host or "")
  if same and (previous.title_text == text or (previous.title_identity == identity
      and now - (previous.discovered_at or 0) < host.discover_interval)) then
    layers, confidence, discovered_at = previous.layers, previous.confidence, previous.discovered_at
  else
    local found, why
    if opts.discover == false then found, why = nil, "unsupported"
    else found, why = host.discover(rex_host, place) end
    if found == nil then confidence = "outer" else layers = found and { found } or {} end
    if found == nil and why == "unsupported" then confidence = nil end
    discovered_at = now
  end
  for _, layer in ipairs(layers or {}) do host.apply_layer(place, layer) end
  place.layers, place.confidence, place.title_text = layers, confidence, text
  place.title_identity, place.discovered_at = identity, discovered_at
  if confidence == "outer" and title_host and title_host ~= host.remote_hostname(rex_host, place) then
    place.chain = place.label .. " " .. ui.glyphs.chevron_right:pad() .. "?"
  end
  -- A remote "sudo -i" shell reports its own user in the title.
  if title_user and place.user and title_user ~= place.user and not place.privileged then
    place.login_user, place.user, place.privileged = place.user, title_user, title_user == "root" or nil
  end
  place.cwd, place.cwd_source = cwd, source or (place.cwd_source ~= "exec" and "home" or place.cwd_source)
  place.evidence = evidence
  return place
end

-- Running commands on the resolved machine ------------------------------------

local function ipv6(address)
  local ipv4 = address:match(":(%d+%.%d+%.%d+%.%d+)$")
  if ipv4 then
    for octet in ipv4:gmatch("%d+") do
      if #octet > 3 or tonumber(octet) > 255 then return false end
    end
    address = address:sub(1, -#ipv4 - 1) .. "0:0"
  end
  local left, right = address:match("^(.-)::(.*)$")
  local groups = 0
  for _, side in ipairs({ left or address, right }) do
    if side ~= "" then
      for part in (side .. ":"):gmatch("([^:]*):") do
        if not part:match("^%x%x?%x?%x?$") then return false end
        groups = groups + 1
      end
    end
  end
  return (right ~= nil and groups < 8) or (right == nil and groups == 8)
end

-- "user@host:port" or "user@[v6%25zone]:port" (a URI authority) to the
-- OpenSSH destination operand and port. nil for anything ssh could read as an
-- option or that is not a plain host name.
function host.destination(authority)
  if type(authority) ~= "string" then return nil end
  local user, hostport = authority:match("^([^@]+)@(.+)$")
  if user and not user:match("^[%w_][%w_.+-]*$") then return nil end
  hostport = hostport or authority
  local address, suffix
  if hostport:sub(1, 1) == "[" then
    address, suffix = hostport:match("^%[([^%]]+)%](.*)$")
    if not address then return nil end
    local ip, zone = address:match("^([^%%]+)%%25([%w_.-]+)$")
    if not ipv6(ip or address) then return nil end
    if zone then address = ip .. "%" .. zone end
  else
    address, suffix = hostport:match("^([%w_][%w_.-]*)(.*)$")
    if not address then return nil end
  end
  local port
  if suffix ~= "" then
    port = suffix:match("^:(%d+)$")
    if not port or #port > 5 or tonumber(port) < 1 or tonumber(port) > 65535 then return nil end
  end
  return (user and user .. "@" or "") .. address, port
end

-- One POSIX shell word. The remote login shell joins ssh's command words.
function host.quote(word)
  if type(word) ~= "string" or word:find("%z") then return nil, "Invalid command argument" end
  return "'" .. word:gsub("'", "'\\''") .. "'"
end

local runtime = { masters = {}, mux_dir = nil }
host.master_ttl = 60

local function exec_available() return type(rex) == "table" and rex.exec ~= nil end

-- A private ControlPath folder for viewer connections, created once.
function host.mux_dir()
  if runtime.mux_dir ~= nil then return runtime.mux_dir or nil end
  runtime.mux_dir = false
  if not exec_available() then return nil end
  local uid = require("dot.sys").at():uid()
  if not uid then return nil end
  local base = os.getenv("XDG_RUNTIME_DIR") or os.getenv("TMPDIR") or "/tmp"
  local dir = base:gsub("/+$", "") .. "/rex-ssh-" .. uid
  -- Unix socket paths stop near 104 bytes. %C expands to 40 characters and
  -- ssh appends a 17-character suffix while it creates a master.
  if #dir + 41 + 18 > 100 then dir = "/tmp/rex-ssh-" .. uid end
  if require("dot.sys").at():mkdir(dir, { parents = true, mode = "700" }) then runtime.mux_dir = dir end
  return runtime.mux_dir or nil
end

local function connection(where, port_last)
  local ssh = where.ssh or {}
  local words = {}
  for _, word in ipairs(ssh.argv or {}) do words[#words + 1] = word end
  if ssh.port and not port_last then
    words[#words + 1] = "-p"
    words[#words + 1] = tostring(ssh.port)
  end
  return words, ssh.dest
end

-- True when the user's own configuration has a live master for this
-- destination. Viewers then ride that authenticated session (2FA, passwords).
function host.user_master(where, now, exec)
  local words, dest = connection(where)
  if not dest or not exec_available() then return false end
  local key = table.concat(words, "\0") .. "\0" .. dest
  now = now or os.time()
  local cached = runtime.masters[key]
  if cached and now - cached.at < host.master_ttl then return cached.live end
  local argv = { "ssh" }
  for _, word in ipairs(words) do argv[#argv + 1] = word end
  for _, word in ipairs({ "-oBatchMode=yes", "-O", "check", "--", dest }) do argv[#argv + 1] = word end
  local result = (exec or rex.exec)(argv, { timeout = 2 })
  local live = result and result.ok or false
  runtime.masters[key] = { at = now, live = live }
  return live
end

-- False while a pane's machine is not known: still being looked up, or lost.
-- Such a place never stands for this machine.
function host.known(where)
  return where ~= nil and where.kind ~= "pending" and where.kind ~= "unreachable"
end

-- True when an action may be offered on the place the page shows: it is known,
-- and the last lookup of a followed pane found that same place. A tab that is
-- not shown keeps an older place until it hears of the move.
function host.ready(app)
  if not app.where_source then return app.where == nil or host.known(app.where) end
  local latest = ui.observed(app, "ui.host")
  return host.known(app.where) and latest ~= nil and not latest.error and latest.data ~= nil
    and latest.data.id == app.where.id
end

-- argv to run on where's machine. Without a place, or for a local one, argv is
-- returned as given. A place that is not known gets no command at all. SSH
-- replays the pane's options, never prompts (BatchMode) and multiplexes
-- through the user's live master or a private one. opts.interactive allocates
-- a terminal and allows prompts; opts.mux = false opens a plain connection.
-- Pass the exec of a query or mutation as opts.exec to look up a master there.
function host.command(where, argv, opts)
  opts = opts or {}
  if where and not host.known(where) then
    return nil, where.kind == "pending" and "The host is not known yet" or "The work pane is gone"
  end
  if type(argv) ~= "table" or type(argv[1]) ~= "string" or argv[1] == "" then return nil, "Missing command" end
  local words = {}
  for i = 1, #argv do
    if type(argv[i]) ~= "string" or argv[i]:find("%z") then return nil, "Invalid command argument" end
    words[i] = argv[i]
  end
  -- Layers wrap the command innermost first: a container exec, then any
  -- nested ssh hop (run with that hop's own configuration).
  local via = where and where.via or {}
  for i = #via, 1, -1 do
    local hop, wrapped = via[i], nil
    if hop.kind == "container" then
      wrapped = { hop.engine or "docker", "exec", "-i" }
      if hop.user then wrapped[#wrapped + 1] = "-u" wrapped[#wrapped + 1] = hop.user end
      wrapped[#wrapped + 1] = hop.name
      for _, word in ipairs(words) do wrapped[#wrapped + 1] = word end
    elseif hop.kind == "ssh" then
      wrapped = { "ssh", "-T" }
      for _, word in ipairs(hop.argv or {}) do wrapped[#wrapped + 1] = word end
      for _, word in ipairs({ "-oBatchMode=yes", "-oConnectTimeout=5", "--", hop.dest }) do wrapped[#wrapped + 1] = word end
      local quoted = {}
      for j, word in ipairs(words) do quoted[j] = host.quote(word) end
      wrapped[#wrapped + 1] = table.concat(quoted, " ")
    end
    if wrapped then words = wrapped end
  end
  if not where or not where.ssh then
    if where and where.kind == "ssh" then return nil, "This connection cannot run commands" end
    return words
  end
  local replay, dest = connection(where, true)
  if not dest then return nil, "This connection cannot run commands" end
  local ssh = { "ssh", opts.interactive and "-tt" or "-T" }
  for _, word in ipairs(replay) do ssh[#ssh + 1] = word end
  if not opts.interactive then
    ssh[#ssh + 1] = "-oBatchMode=yes"
    ssh[#ssh + 1] = "-oConnectTimeout=" .. tostring(opts.connect_timeout or 5)
    if opts.mux ~= false and where.mux ~= false and not host.user_master(where, nil, opts.exec) then
      local dir = host.mux_dir()
      if dir then
        ssh[#ssh + 1] = "-oControlMaster=auto"
        ssh[#ssh + 1] = "-oControlPath=" .. dir .. "/%C"
        ssh[#ssh + 1] = "-oControlPersist=600"
      end
    end
  end
  if where.ssh.port then
    ssh[#ssh + 1] = "-p"
    ssh[#ssh + 1] = tostring(where.ssh.port)
  end
  ssh[#ssh + 1] = "--"
  ssh[#ssh + 1] = dest
  for i = 1, #words do words[i] = host.quote(words[i]) end
  ssh[#ssh + 1] = table.concat(words, " ")
  return ssh
end

local reasons = {
  { "auth", { "Permission denied", "Too many authentication failures", "no matching host key type" } },
  { "hostkey", { "Host key verification failed", "REMOTE HOST IDENTIFICATION HAS CHANGED", "No ED25519 host key is known",
    "host key is known for" } },
  { "timeout", { "timed out", "Connection timed out", "Operation timed out" } },
  { "refused", { "Connection refused" } },
  { "resolve", { "Could not resolve hostname", "Name or service not known", "nodename nor servname" } },
  { "unreachable", { "No route to host", "Network is unreachable", "Connection closed by", "Connection reset" } },
}
local messages = {
  auth = "Sign in with ssh in the pane first; viewers never ask for passwords",
  hostkey = "The host key is unknown or changed; connect once with ssh to check it",
  timeout = "The host did not answer in time",
  refused = "The host refused the SSH connection",
  resolve = "The host name does not resolve",
  unreachable = "The host is unreachable",
  ["missing-tool"] = "A required program is missing on that machine",
}

-- Failure reason for an exec result: auth, hostkey, timeout, refused,
-- resolve, unreachable or missing-tool, with a short message. nil on success.
function host.classify(result, err)
  if result and result.ok then return nil end
  -- Rex ends a command that runs too long with code -1 and says so only here.
  if result and result.timed_out then return "timeout", messages.timeout end
  local text = ((result and result.stderr) or "") .. "\n" .. tostring(err or "")
  local code = result and result.code
  if code == 255 or code == nil then
    for _, entry in ipairs(reasons) do
      for _, needle in ipairs(entry[2]) do
        if text:find(needle, 1, true) then return entry[1], messages[entry[1]] end
      end
    end
    if code == nil and text:lower():find("timeout", 1, true) then return "timeout", messages.timeout end
  end
  if code == 127 or text:find("command not found", 1, true) then
    return "missing-tool", messages["missing-tool"]
  end
end

-- Whether the text of a failure says that signing in failed. Never repeat that
-- unasked: a host may lock out somebody who fails again and again.
function host.sign_in_failed(text)
  text = tostring(text):lower()
  for _, words in ipairs({ "sign in", "permission denied", "publickey", "authentication" }) do
    if text:find(words, 1, true) then return true end
  end
  return false
end

-- rex.exec on where's machine, or the exec of a query or mutation as opts.exec.
-- A failed result carries reason and message.
function host.exec(where, argv, opts)
  opts = opts or {}
  local command, problem = host.command(where, argv, opts)
  if not command then return nil, problem end
  local result, err = (opts.exec or rex.exec)(command, opts)
  local reason, message = host.classify(result, err)
  if result and reason then result.reason, result.message = reason, message end
  return result, err, reason
end

-- rex.exec.start on where's machine. Classify the finished result with
-- ui.host.classify. app:exec and app:read_async accept host.command argv too.
function host.start(where, argv, opts)
  local command, problem = host.command(where, argv, opts)
  if not command then return nil, problem end
  return rex.exec.start(command, opts)
end

-- Forget cached masters and the mux folder (tests and Ctrl+R retries).
function host.reset()
  runtime.masters, runtime.mux_dir = {}, nil
  machine, retry_at = nil, 0
end

-- Port forwards through the place's shared connection -----------------------

-- ssh -O <op> through the master that host.command uses for this place.
-- exec is that of a query or mutation, to look up the master there.
function host.control(where, op, extra, exec)
  local words, dest = connection(where, false)
  if not dest then return nil, "This connection cannot forward ports" end
  local argv = { "ssh" }
  for _, word in ipairs(words) do argv[#argv + 1] = word end
  if not host.user_master(where, nil, exec) then
    local dir = host.mux_dir()
    if not dir then return nil, "No private SSH control folder" end
    argv[#argv + 1] = "-oControlPath=" .. dir .. "/%C"
  end
  argv[#argv + 1] = "-oBatchMode=yes"
  argv[#argv + 1] = "-O"
  argv[#argv + 1] = op
  for _, word in ipairs(extra or {}) do argv[#argv + 1] = word end
  argv[#argv + 1] = "--"
  argv[#argv + 1] = dest
  return argv
end

-- A free loopback port on this machine.
function host.free_port(exec)
  local result = backend().run({ exec = exec or rex.exec }, "host", { "free-port" }, { timeout = 3 })
  return result and result.ok and tonumber(result.stdout:match("%d+")) or nil
end

-- Forwards 127.0.0.1:<local> here to <target_host>:<port> on where's machine.
-- Returns the local port and the -L spec (for cancel_forward), or nil and a
-- message. A third result is the spec of a forward that was asked for but not
-- confirmed: without an answer from ssh it can exist all the same. The master
-- is opened first, so the forward rides one connection. Pass the exec of a
-- query or mutation as opts.exec to do all of it there.
function host.forward(where, port, opts)
  opts = opts or {}
  if not where or not where.ssh then return nil, "Only SSH places forward ports" end
  local exec = opts.exec or rex.exec
  local opened = host.exec(where, { "true" }, { timeout = 10, exec = opts.exec })
  if not opened or not opened.ok then
    return nil, (opened and opened.message) or "Cannot reach " .. tostring(where.label)
  end
  local local_port = opts.local_port or host.free_port(exec)
  if not local_port then return nil, "No free local port" end
  local spec = ("127.0.0.1:%d:%s:%d"):format(local_port, opts.target or "127.0.0.1", port)
  local argv, problem = host.control(where, "forward", { "-L", spec }, opts.exec)
  if not argv then return nil, problem end
  local result = exec(argv, { timeout = 5 })
  if not result or not result.ok then
    local reason = result and (result.stderr or ""):gsub("%s+$", "") or ""
    return nil, reason ~= "" and reason or "Cannot forward port " .. port, spec
  end
  return local_port, spec
end

function host.cancel_forward(where, spec)
  local argv = host.control(where, "cancel", { "-L", spec })
  local result = argv and rex.exec(argv, { timeout = 5 })
  return result and result.ok or false
end

-- One host badge for every plugin -------------------------------------------

local badge_styles = { ["local"] = "success", ssh = "accent", container = "special", rex = "info", unreachable = "warning" }
local badge_icons = { ["local"] = "local", ssh = "host", container = "remote", rex = "rex_host", unreachable = "warning" }

-- The place for data on the viewer's own machine: "Local", or the Rex host
-- the viewer was bundled to. Plugins whose data does not follow a pane
-- (a store, a browsed location) pass it to host.route and host.segment.
-- It never runs a command. Ask for it in every frame, since a Rex host's name
-- comes a moment later.
function host.here()
  if ui.remote then
    return { kind = "local", rex = true, id = "rex", label = shown_name() }
  end
  return { kind = "local", id = "local", label = "Local" }
end

-- An SSH place for a destination a plugin reaches itself ("user@host:port"),
-- such as a browsed authority or a store host. arrow names another way
-- there ("Mesh → ").
function host.remote_place(dest, arrow)
  return { kind = "ssh", id = "ssh:" .. tostring(dest), label = tostring(dest), arrow = arrow }
end

-- How the viewer works there: "local" (viewer and data on this machine),
-- "rex" (the viewer was bundled to another Rex host and runs beside the
-- data), "ssh" (the viewer runs here and sends commands over SSH). nil for an
-- unreachable pane. A container inherits the mode of the hop that reaches it.
function host.mode(where)
  if not where or where.kind == "unreachable" then return nil end
  if where.kind == "ssh" or where.ssh then return "ssh" end
  for _, hop in ipairs(where.via or {}) do
    if hop.kind == "ssh" then return "ssh" end
  end
  if where.rex or ui.remote then return "rex" end
  return "local"
end

-- Short text for a place: "Local", "rigbox", "rigbox › inner", "root@web".
-- Narrow widths fall back to the innermost name; below host.badge_min
-- columns the badge is hidden (nil).
host.badge_min = 40
local function budget_for(width, share)
  return width and math.max(16, math.floor(width / (share or 3))) or math.huge
end
local function fit_label(where, budget)
  local name = where.label or "?"
  if where.kind == "local" and not where.privileged and not where.rex then name = "Local" end
  local user = where.privileged and where.user and where.user .. "@" or ""
  local full = user .. (where.chain or name)
  if ui.width(full) <= budget then return full end
  local short = user .. name
  if ui.width(short) <= budget then return short end
  return ui.fit_head(name, budget)
end
function host.label(where, width)
  if not where then return nil end
  if width and width < host.badge_min then return nil end
  return fit_label(where, width and math.max(8, math.floor(width / 4)) or math.huge)
end

-- The arrow that says how the data is reached: "SSH → rigbox", "Rex → devbox".
host.arrows = setmetatable({}, { __index = function(_, mode)
  local G = ui.glyphs
  if mode == "ssh" then return "SSH" + G.arrow_right + "" end
  if mode == "rex" then return "Rex" + G.arrow_right + "" end
end })
local function arrow_text(where, mode, budget)
  local arrow = where.arrow or host.arrows[mode]
  local is_local = where.kind == "local" and not where.rex and not where.privileged and not where.chain
  if not arrow or is_local then return fit_label(where, budget) end
  -- The arrow stays while the innermost name still fits whole beside it.
  local room = budget - ui.width(arrow)
  local inner = (where.privileged and where.user and where.user .. "@" or "") .. (where.label or "?")
  if ui.width(inner) <= room then return arrow .. fit_label(where, room) end
  return fit_label(where, budget)
end

local function glyph(name, icons) return ui.glyph(name, icons == false and "unicode" or nil) end
local function kind_of(where)
  if where.kind == "local" and (where.rex or ui.remote) then return "rex" end
  return where.kind
end

-- route = ui.host.route(where, width, opts): Powerline segments from where
-- the viewer runs to where the data is, the design Tasks' board badge set:
--   Local                      viewer and data here (opts.name adds a segment)
--   Rex → devbox               the viewer runs on another Rex host
--   Local  ›  SSH → rigbox     the viewer runs here and reaches rigbox over SSH
--   Rex → devbox  SSH → rigbox a bundled viewer reaching on over SSH
-- Narrow widths drop the origin, then extra segments, then the arrow word.
-- opts: icons, name (this machine's name for a local place), alias (shown
-- in parentheses after an SSH destination), budget (cells; default the
-- whole width), origin = false to never show where the viewer runs.
function host.route(where, width, opts)
  opts = opts or {}
  if not where then return nil end
  if width and width < host.badge_min then return nil end
  local budget = opts.budget or width or math.huge
  local mode, kind = host.mode(where), kind_of(where)
  local icons = opts.icons
  local function used(list)
    local total = 0
    for _, s in ipairs(list) do total = total + ui.width(s.text) + (s.icon and 2 or 0) + 3 end
    return total
  end
  -- opts.budget counts text; a whole width also pays for icon and padding.
  local dest = { text = arrow_text(where, mode, opts.budget or budget - 4), icon = glyph(badge_icons[kind] or "host", icons),
    style = badge_styles[kind] or "accent", mode = mode }
  if where.confidence == "outer" then dest.text = dest.text .. " ?" end
  if mode == "ssh" and opts.alias and opts.alias ~= where.label then
    local tagged = dest.text .. "  (" .. opts.alias .. ")"
    if ui.width(tagged) + 6 <= budget then dest.text = tagged end
  end
  local segments = { dest }
  if mode == "local" and opts.name and opts.name ~= "" then
    local extra = { text = opts.name }
    if used(segments) + used({ extra }) <= budget then segments[2] = extra end
  end
  if mode == "ssh" and opts.origin ~= false then
    local origin = ui.remote
      and { text = "Rex" + ui.glyphs.arrow_right + shown_name(), icon = glyph("rex_host", icons), style = "info", mode = "rex" }
      or { text = opts.name and opts.name ~= "" and opts.name or "Local", icon = glyph("local", icons), style = "success",
        mode = "local" }
    if used(segments) + used({ origin }) <= budget then table.insert(segments, 1, origin) end
  end
  return segments
end

-- The destination segment alone, for ui.status, ui.rule or tab divider
-- segments: "Local", "SSH → rigbox", "Rex → devbox". Its text takes at most
-- a third of the width (16 cells or more) and hides below host.badge_min.
function host.segment(where, width, icons)
  local route = host.route(where, width, { icons = icons, origin = false, budget = budget_for(width) })
  return route and route[#route] or nil
end

-- Styled spans for a rule badge or tab divider badge. name (a local
-- machine's host name) follows a Local badge when it fits in width.
function host.badge(where, width, icons, name)
  local segment = host.segment(where, width, icons)
  if not segment then return nil end
  local spans = { { " " .. (segment.icon and segment.icon .. " " or "") .. segment.text .. " ", segment.style } }
  if name and name ~= "" and segment.mode == "local" and not where.chain
      and ui.measure(spans) + ui.width(name) + 2 <= budget_for(width) + 4 then
    spans[2] = { " " .. name .. " ", "muted" }
  end
  return spans
end

-- Keeps app.where on the work pane's machine. A query looks the pane up in the
-- background every opts.interval seconds (1), so ssh, ps or a slow host never
-- hold up input. Pages that follow the same pane share the answer. There is no
-- nested-layer scan unless opts.layers.
-- When the machine changes it pulses the divider, shows "Now on rigbox" / "Back
-- on Local" and calls on_change(app, where, previous). A changed directory on
-- the same machine calls on_cwd(app, where, previous) when given.
-- Nothing waits for the first lookup. app.where starts as the place that another
-- page already found, or as one of kind "pending", and on_change delivers the
-- first one. Show the page at once, and act only on a place that host.known accepts.
function host.follow(app, opts)
  opts = opts or {}
  local rex_host = opts.rex or rex
  local source = { rex = rex_host, block = opts.block, discover = opts.layers == true, peek = opts.peek == true }
  app.where_source = source
  -- Leave out what changes with every command or title and shows nowhere.
  local function lasting(where)
    where.evidence = nil
    if where.kind == "local" then where.fg_pid = nil end
    if not source.discover then where.title_text, where.title_identity, where.discovered_at = nil, nil, nil end
    return where
  end
  local function look(reader, previous)
    return lasting(host.where(reader, opts.block, previous, { discover = source.discover, peek = source.peek }))
  end

  local arrived
  local function take(where, result)
    local previous = app.where
    if result.error then return end
    -- Until a first place is known there is no move to announce, but the page
    -- hears of each answer, so it can load what it could not before.
    if not arrived then
      if where.id == previous.id then return end
      app.where, arrived = where, host.known(where)
      if opts.on_change then opts.on_change(app, where, previous) end
      return
    end
    -- After that, a pane that cannot be read keeps the last place on display,
    -- and host.ready refuses. opts.unreachable hears about it too.
    if where.kind == "unreachable" and not opts.unreachable then return end
    app.where = where
    if where.id ~= previous.id then
      if app.pulse then app:pulse() end
      if app.notify then
        local text = where.kind == "unreachable" and "Lost the work pane" or
          ((where.kind == "local" and "Back on " or "Now on ") .. (host.label(where) or where.label or "?"))
        app:notify(text, { kind = where.kind == "unreachable" and "warning" or "info", ttl = 3 })
      end
      if opts.on_change then opts.on_change(app, where, previous) end
    elseif where.cwd ~= previous.cwd and opts.on_cwd then
      opts.on_cwd(app, where, previous)
    end
  end

  local cache = ui.queries(app.host)
  local key = { "ui.host", opts.block or false, source.discover, source.peek }
  -- Without keep, nothing is left of a pane once its last page has closed.
  app.where = app.where or cache:get(key) or { kind = "pending", id = "pending", label = "Finding host" }
  arrived = host.known(app.where)
  function source.found(where)
    app.where, arrived = where, host.known(where)
    cache:set(key, lasting(where))
  end
  local every = opts.interval or 1
  ui.observe(app, "ui.host", {
    key = key, stale = every, every = every, idle_every = opts.idle_every or every, hidden_every = opts.hidden_every,
    idle_after = opts.idle_after, keep = 0, pulse = false,
    fetch = function(exec, ctx) return look({ exec = exec, block = rex_host.block }, ctx.data) end,
  }, take)
  return app.where
end

-- For a page that looked the work pane up itself and shows that place now. The
-- next lookup is compared with it. Without this, a pane that went back meanwhile
-- to where the last lookup saw it would seem not to have moved.
function host.found(app, where)
  app.where_source.found(where)
end

-- The place to act on, looked up again right now. Call it first in a mutation
-- with the ID the user agreed to. Never uses an earlier or shared answer.
-- Returns nil and a reason when the pane moved, closed or cannot be read, and
-- the action must not run. A page that follows no pane keeps its own place.
function host.verify(exec, app, expected)
  local source, where = app.where_source, app.where or host.here()
  if source then
    where = host.where({ exec = exec, block = source.rex.block }, source.block, nil,
      { discover = source.discover, peek = source.peek, fresh = true })
  end
  if not host.known(where) then return nil, "The work pane is gone" end
  if not expected or where.id ~= expected then return nil, "The pane is on another host now" end
  return where
end

-- True when two results point at the same machine and directory.
function host.same(a, b)
  if not a or not b then return a == b end
  return a.kind == b.kind and a.id == b.id and a.cwd == b.cwd
end
