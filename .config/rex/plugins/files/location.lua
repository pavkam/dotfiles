-- Local and SSH files share the same argv and metadata protocol.
local fs = {}

-- The toolkit's host layer validates SSH authorities and builds ssh argv.
-- Viewers pass the toolkit when loading this module; standalone loads (tests)
-- read host.lua next to it in the checkout.
local toolkit = ...
local host = type(toolkit) == "table" and toolkit.host
if not host then
  local here = debug.getinfo(1, "S").source:gsub("^@", "")
  local holder = {}
  assert(loadfile((here:gsub("plugins/files/location%.lua$", "lib/ui/host.lua"))))(holder)
  host = holder.host
end
-- The toolkit's glyph table, for the few messages that carry a symbol. Standalone loads read it next to host.lua.
local glyph_table
local function glyphs()
  if not glyph_table then
    local ui = type(toolkit) == "table" and toolkit.glyphs and toolkit
    if not ui then
      local here = debug.getinfo(1, "S").source:gsub("^@", "")
      ui = assert(loadfile((here:gsub("plugins/files/location%.lua$", "lib/ui.lua"))))()
    end
    glyph_table = ui.glyphs
  end
  return glyph_table
end
-- Keep the URI authority in the location. OpenSSH receives the port as an
-- option and an IPv6 literal without URI brackets in its destination operand.
local ssh_destination = host.destination

local function valid_location(loc)
  return type(loc) == "table" and type(loc.path) == "string"
    and loc.path:sub(1, 1) == "/" and not loc.path:find("%z")
    and (loc.host == nil or ssh_destination(loc.host) ~= nil)
end

local function hex(byte)
  return ("%%%02X"):format(byte:byte())
end

-- Only presentation strings are escaped. Entry names and argv remain byte-exact.
local function printable(text)
  return (text:gsub("[%z\1-\31\127-\255][\128-\191]*", function(bytes)
    local lead, n = bytes:byte(), #bytes
    local second = bytes:byte(2)
    if n == 2 and lead >= 194 and lead <= 223 and (lead ~= 194 or second >= 160) then return bytes end
    if n == 3 and lead >= 224 and lead <= 239 and (lead ~= 224 or second >= 160)
      and (lead ~= 237 or second < 160) then return bytes end
    if n == 4 and lead >= 240 and lead <= 244 and (lead ~= 240 or second >= 144)
      and (lead ~= 244 or second < 144) then return bytes end
    return (bytes:gsub(".", hex))
  end))
end

-- ssh options a work pane used for an authority (-F, -J, -i, -o …). Files
-- opened from a pane running plain ssh replay them for that host only.
fs.ssh_options = {}
function fs.use_ssh_options(authority, argv)
  if type(authority) ~= "string" or type(argv) ~= "table" then return end
  for _, word in ipairs(argv) do
    if type(word) ~= "string" or word:find("%z") then return end
  end
  fs.ssh_options[authority] = argv
end

-- The ui.host place for a location: nil for this machine, else its SSH host.
function fs.where(loc)
  if not loc.host then return nil end
  local dest, port = ssh_destination(loc.host)
  return { kind = "ssh", id = "ssh:" .. loc.host, ssh = { dest = dest, port = port, argv = fs.ssh_options[loc.host] } }
end

-- loc selects the host. Callers pass the paths their command needs explicitly.
-- exec looks for a live SSH master, so a query or mutation passes its own.
function fs.command(loc, argv, interactive, exec)
  if not valid_location(loc) then return nil, "Invalid file location" end
  return host.command(fs.where(loc), argv, { interactive = interactive, connect_timeout = 5, exec = exec })
end

-- dot.backend from the Rex session, or from this checkout's lib when a test
-- loads this file on its own.
local function dot_backend()
  local ok, module = pcall(require, "dot.backend")
  if ok then return module end
  local lib = debug.getinfo(1, "S").source:gsub("^@", ""):gsub("plugins/files/location%.lua$", "lib")
  package.path = lib .. "/?.lua;" .. package.path
  return require("dot.backend")
end

-- The Files backend (dot.backend) on loc's machine. Remote argv goes through
-- fs.command, so the pane's ssh options and the connect timeout apply.
function fs.backend(loc, exec)
  local where = fs.where(loc)
  local via = where and { command = function(_, words, opts)
    return fs.command(loc, words, nil, opts and opts.exec)
  end }
  local target = { exec = rex.exec, host = via or host, where = where, command_opts = { connect_timeout = 5 } }
  return exec and dot_backend().through(target, exec) or target
end

-- A Files location for a ui.host place: the local cwd, or the remote shell's
-- directory on a plain ssh host (title paths may start with ~). The pane's
-- ssh options are kept for that authority. nil and a message otherwise.
-- Pass the exec of a query or effect, since the far side has to answer.
function fs.locate(where, exec)
  if not where then return nil, "No work pane" end
  if where.kind == "local" then
    if where.cwd and where.cwd:sub(1, 1) == "/" then return { path = where.cwd } end
    return nil, "The pane's directory is unknown"
  end
  if where.kind ~= "ssh" or not where.ssh or where.via or not host.destination(where.ssh.dest) then
    return nil, "Files cannot browse " .. tostring(where.chain or where.label)
  end
  local target = { exec = rex.exec, host = host, where = where, command_opts = { connect_timeout = 5 } }
  if exec then target = dot_backend().through(target, exec) end
  local result, problem = dot_backend().run(target, "files", { "locate", where.cwd or "" }, { timeout = 10 })
  local path = result and result.ok and result.stdout:match("^(/[^\n]*)")
  if not path then return nil, (result and result.message) or problem or "Cannot reach " .. where.label end
  fs.use_ssh_options(where.ssh.dest, where.ssh.argv)
  return { host = where.ssh.dest, path = path }
end

-- ssh ends with 255 when the connection breaks, often without a word. A line
-- that says something else stays with it.
local function connection_lost(loc, stderr)
  local text, said = "The connection to " .. loc.host .. " was lost", nil
  for line in (stderr or ""):gmatch("[^\r\n]+") do
    local low = line:lower()
    if low:find("closed by", 1, true) or low:find("broken pipe", 1, true) or low:find("not responding", 1, true)
      or low:find("disconnect", 1, true) or low:find("^connection to .* closed") then return text end
    if line:find("%S") and not line:find("^Warning: ") and not line:find("^%*%* ") then said = line end
  end
  return said and text .. " (" .. said:match("^%s*(.-)%s*$") .. ")" or text
end

local function command_output(loc, name, result, failure)
  if result and result.ok then return result.stdout end
  -- SSH failures read as a next step, not as ssh's own stderr.
  local reason, message = host.classify(result, failure)
  if not reason and loc.host and result and result.code == 255 then
    reason, message = "lost", connection_lost(loc, result.stderr)
  end
  local detail = reason and message or failure or (result and result.stderr)
  if not detail or detail == "" then
    detail = name .. " failed" .. (result and result.code and " (exit " .. result.code .. ")" or "")
  end
  -- A program that names itself on every line has said several things, as tar does
  -- through the backend. Any other line break can belong to a name and stays escaped.
  detail = detail:gsub("[\r\n]+$", "")
  for _, program in ipairs({ name, "tar" }) do
    detail = detail:gsub("[\r\n]+" .. program:gsub("%p", "%%%0") .. ": ", function() return "; " .. program .. ": " end)
  end
  return nil, printable(detail)
end

-- Whether nobody knows if the command did its work: no answer, a lost
-- connection, a timeout or a signal. An exit code of its own is an answer.
local function unsure(result, err)
  if not result then return not (err and err:find("executable file not found", 1, true)) end
  local code = result.code
  return result.timed_out == true or type(code) ~= "number" or code < 0 or code > 127
end

function fs.run(loc, argv, opts, exec)
  local command, err = fs.command(loc, argv, nil, exec)
  if not command then return nil, err end
  local result, problem = (exec or rex.exec)(command, opts or { timeout = 30 })
  local output, failure = command_output(loc, argv[1], result, problem)
  if output then return output end
  return nil, failure, unsure(result, problem)
end

-- The argv that runs "files <args…>" in the backend on loc's machine.
function fs.backend_command(loc, args, exec)
  if not valid_location(loc) then return nil, "Invalid file location" end
  return dot_backend().command(fs.backend(loc, exec), "files", args)
end

-- Runs "files <args…>" there: its stdout, or nil, a readable message and
-- whether the command may have done its work all the same.
function fs.backend_run(loc, args, opts, exec)
  if not valid_location(loc) then return nil, "Invalid file location" end
  for _, word in ipairs(args) do
    if type(word) ~= "string" or word:find("%z") then return nil, "Invalid file argument" end
  end
  local result, err = dot_backend().run(fs.backend(loc, exec), "files", args, opts or { timeout = 30 })
  local output, failure = command_output(loc, "files", result, err)
  if output then return output end
  return nil, failure, unsure(result, err)
end

local function uri_path(path)
  return (path:gsub("([^%w/_.~-])", hex):gsub("^/~(/?)", "/%%7E%1"))
end

function fs.format(loc)
  if not valid_location(loc) then return nil, "Invalid file location" end
  if loc.host then return "ssh://" .. loc.host .. uri_path(loc.path) end
  if printable(loc.path) ~= loc.path then return "file://" .. uri_path(loc.path) end
  return loc.path
end

local function decode_uri(path)
  if path:gsub("%%%x%x", ""):find("%%") then return nil, "Invalid percent escape in file URI" end
  local decoded = path:gsub("%%(%x%x)", function(pair) return string.char(tonumber(pair, 16)) end)
  if decoded:find("%z") then return nil, "A file path cannot contain NUL" end
  return decoded
end

local function join(parent, child)
  return (parent:gsub("/+$", "")) .. "/" .. child
end

local function normalize(path)
  local parts = {}
  for part in path:gmatch("[^/]+") do
    if part == ".." then
      parts[#parts] = nil
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return "/" .. table.concat(parts, "/")
end

function fs.parse(text, base, exec)
  if type(text) ~= "string" or text == "" or text:find("%z") then return nil, "Enter a file location" end
  if base and not valid_location(base) then return nil, "Invalid base location" end
  local host, path = base and base.host, text
  local home, err
  if text:sub(1, 6) == "ssh://" then
    local raw
    host, raw = text:match("^ssh://([^/]*)(.*)$")
    if not ssh_destination(host) then return nil, "Invalid SSH authority (user, host or port)" end
    home = raw == "" or raw == "/~" or raw:sub(1, 3) == "/~/"
    path, err = decode_uri(home and raw:sub(4) or raw)
  elseif text:sub(1, 7) == "file://" then
    host = nil
    path, err = decode_uri(text:sub(8))
    if path and path:sub(1, 1) ~= "/" then return nil, "A local file URI needs an absolute path" end
  elseif text == "~" or text:sub(1, 2) == "~/" then
    home, path = true, text:sub(3)
  end
  if not path then return nil, err end
  if home or path:sub(1, 1) ~= "/" then
    local anchor = base and base.path
    if home or not anchor then
      anchor, err = fs.backend_run({ host = host, path = "/" }, { "anchor", home and "home" or "cwd" }, nil, exec)
      if not anchor then return nil, err end
      if anchor:sub(1, 1) ~= "/" or anchor:find("%z") then return nil, "Could not resolve the base directory" end
    end
    path = join(anchor, path)
  end
  return { host = host, path = normalize(path) }
end

local kinds = { ["-"] = "file", d = "directory", l = "link" }
local function metadata(row)
  local mode, size, mtime, uid, gid, dir = row:match("^([%a?+%-]+) (%d+) (%-?%d+) (%d+) (%d+) ([01])$")
  if not mode then return nil end
  return {
    kind = kinds[mode:sub(1, 1)] or "other", is_dir = dir == "1", mode = mode,
    size = tonumber(size), mtime = tonumber(mtime),
  }, uid, gid
end

local function scan_argv(loc, action, query, hidden)
  if not valid_location(loc) then return nil, "Invalid file location" end
  if action == "search" then
    if type(query) ~= "string" or query:find("%z") then return nil, "Invalid file search" end
    -- The backend matches a literal, case-insensitive substring of the path.
    return { "search", loc.path, query, hidden and "hidden" or "visible" }
  end
  return { "list", loc.path }
end

local function decode_scan(loc, data, err)
  if not data then return nil, err end
  -- The footer counts both records and bytes. Losing a whole record or just a
  -- slice of a filename in transport must fail even if both frames survive.
  local header = "files\0"
  if data:sub(1, #header) ~= header then return nil, "Incomplete directory listing" end
  local entries, pos = {}, #header + 1
  while pos <= #data do
    local start = data:find("\0", pos, true)
    if not start then break end
    local row = data:sub(pos, start - 1)
    if start == #data then
      if row == ("end %d %d"):format(#entries, pos - #header - 1) then return entries end
      break
    end
    local stop = data:find("\0", start + 1, true)
    local entry = metadata(row)
    if not stop or not entry or stop == start + 1 then return nil, "Invalid file metadata" end
    local relative = data:sub(start + 1, stop - 1)
    entry.name, entry.path = relative:match("[^/]+$"), join(loc.path, relative)
    entries[#entries + 1], pos = entry, stop + 1
  end
  return nil, "Incomplete directory listing"
end

local function scan(loc, action, query, hidden, exec)
  local argv, err = scan_argv(loc, action, query, hidden)
  if not argv then return nil, err end
  -- A remote host that stops answering reads as a timeout, not a hang.
  local limit = loc.host and action == "list" and 20 or 30
  local started = os.time()
  local data, err = fs.backend_run(loc, argv, { timeout = limit }, exec)
  if not data and os.time() - started >= limit - 1 then
    err = ("Listing timed out after %d s"):format(limit) + glyphs().sep + (glyphs().key_ctrl + "R to retry")
  end
  return decode_scan(loc, data, err)
end

function fs.list(loc, exec)
  local entries, err = scan(loc, "list", nil, nil, exec)
  if not entries then return nil, err end
  return entries, nil, loc
end

function fs.search(loc, query, show_hidden, exec)
  return scan(loc, "search", query, show_hidden, exec)
end

-- NUL-delimited so names and link targets can contain whitespace.
local function decode_info(data, err)
  if not data then return nil, err end
  local fields = {}
  for field in (data .. "\0"):gmatch("([^%z]*)%z") do fields[#fields + 1] = field end
  local entry, uid, gid = metadata(fields[1])
  if not entry or (#fields ~= 2 and #fields ~= 8) then return nil, "Invalid file properties" end
  entry.uid, entry.gid = uid, gid
  if entry.kind == "link" then entry.target = printable(fields[2]) end
  -- Older backends return just the stat row and target.
  if #fields == 8 then
    entry.octal = fields[3]
    entry.owner = fields[4] ~= "" and printable(fields[4]) or nil
    entry.group = fields[5] ~= "" and printable(fields[5]) or nil
    entry.atime, entry.ctime, entry.birthtime = tonumber(fields[6]), tonumber(fields[7]), tonumber(fields[8])
  end
  return entry
end

-- The present state of each location, in order, for the question before a
-- write: { identity, kind, size, mtime, mode }, { missing = true } or { problem }.
-- The identity goes back with the write, which refuses when it no longer holds.
function fs.identify(locs, exec)
  local found, first = {}, 1
  while first <= #locs do
    local authority, args = locs[first].host, { "op", "identify" }
    local last = first
    while last <= #locs and locs[last].host == authority and last - first < 200 do
      args[#args + 1] = locs[last].path
      last = last + 1
    end
    local data, err = fs.backend_run(locs[first], args, { timeout = 30 }, exec)
    if not data then return nil, err end
    local fields = {}
    for field in data:gmatch("([^%z]*)%z") do fields[#fields + 1] = field end
    local count = last - first
    if #fields ~= 2 * count + 2 or fields[1] ~= "identities" or fields[#fields] ~= "end " .. count then
      return nil, "Incomplete file properties"
    end
    for i = 1, count do
      local token, text = fields[2 * i], fields[2 * i + 1]
      local item
      if token == "missing" then item = { missing = true }
      elseif token == "error" then item = { problem = printable(text) }
      else
        item = metadata(text)
        if not item then return nil, "Invalid file properties" end
        item.identity = token
      end
      found[#found + 1] = item
    end
    first = last
  end
  return found
end

function fs.info(loc, exec)
  return decode_info(fs.backend_run(loc, { "info", loc.path, "--details" }, { timeout = loc.host and 8 or 30 }, exec))
end

function fs.count_files(loc, exec)
  local raw, problem = fs.backend_run(loc, { "count", loc.path }, { timeout = 3600 }, exec)
  if not raw then return nil, problem end
  local total, status = raw:match("^(%d+) (%a+)\n$")
  if status ~= "complete" and status ~= "incomplete" then return nil, "Invalid file count" end
  return { total = tonumber(total), complete = status == "complete" }
end

return fs
