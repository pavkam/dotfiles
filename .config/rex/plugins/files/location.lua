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
function fs.command(loc, argv, interactive)
  if not valid_location(loc) then return nil, "Invalid file location" end
  return host.command(fs.where(loc), argv, { interactive = interactive, connect_timeout = 5 })
end

-- The Files backend (dot.backend) on loc's machine.
function fs.backend(loc)
  return { exec = rex.exec, host = host, where = fs.where(loc), command_opts = { connect_timeout = 5 } }
end

-- A Files location for a ui.host place: the local cwd, or the remote shell's
-- directory on a plain ssh host (title paths may start with ~). The pane's
-- ssh options are kept for that authority. nil and a message otherwise.
function fs.locate(where)
  if not where then return nil, "No work pane" end
  if where.kind == "local" then
    if where.cwd and where.cwd:sub(1, 1) == "/" then return { path = where.cwd } end
    return nil, "The pane's directory is unknown"
  end
  if where.kind ~= "ssh" or not where.ssh or where.via or not host.destination(where.ssh.dest) then
    return nil, "Files cannot browse " .. tostring(where.chain or where.label)
  end
  local result, problem = host.exec(where, { "sh", "-c",
    'case $1 in "~") set -- "$HOME" ;; "~/"*) set -- "$HOME/${1#??}" ;; esac; '
      .. 'CDPATH= cd -P -- "${1:-$HOME}" 2>/dev/null || cd; pwd -P', "rex-files", where.cwd or "" }, { timeout = 10 })
  local path = result and result.ok and result.stdout:match("^(/[^\n]*)")
  if not path then return nil, (result and result.message) or problem or "Cannot reach " .. where.label end
  fs.use_ssh_options(where.ssh.dest, where.ssh.argv)
  return { host = where.ssh.dest, path = path }
end

local function command_output(name, result, failure)
  if result and result.ok then return result.stdout end
  -- SSH failures read as a next step, not as ssh's own stderr.
  local reason, message = host.classify(result, failure)
  local detail = reason and message or failure or (result and result.stderr)
  if not detail or detail == "" then
    detail = name .. " failed" .. (result and result.code and " (exit " .. result.code .. ")" or "")
  end
  return nil, printable(detail:gsub("[\r\n]+$", ""))
end

function fs.run(loc, argv, opts)
  local command, err = fs.command(loc, argv)
  if not command then return nil, err end
  return command_output(argv[1], rex.exec(command, opts or { timeout = 30 }))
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

function fs.parse(text, base)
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
      local script = home and [[printf '%s' "$HOME"]] or [[printf '%s' "$PWD"]]
      anchor, err = fs.run({ host = host, path = "/" }, { "sh", "-c", script })
      if not anchor then return nil, err end
      if anchor:sub(1, 1) ~= "/" or anchor:find("%z") then return nil, "Could not resolve the base directory" end
    end
    path = join(anchor, path)
  end
  return { host = host, path = normalize(path) }
end

-- stat on BSD and GNU both report the link itself by default. Do one stat per
-- find batch. Its output contains only metadata, so filenames never become lines.
local stat_setup = [[
if stat -c '%A' / >/dev/null 2>&1; then
  flag=-c; fields='%A %s %Y %u %g'
else
  flag=-f; fields='%Sp %z %m %u %g'
fi
]]

local batch = [[
export LC_ALL=C
flag=$1 fields=$2
shift 2
# One stat for the whole batch. Only when an entry vanished between find and
# stat (busy /tmp) rebuild the list without it; that loop is quadratic, so it
# must not run on every batch.
if ! rows=$(stat "$flag" "$fields" "$@" 2>/dev/null); then
  for f do
    shift
    if [ -e "$f" ] || [ -L "$f" ]; then set -- "$@" "$f"; fi
  done
  if [ "$#" -eq 0 ]; then printf '0 0\n'; exit 0; fi
  rows=$(stat "$flag" "$fields" "$@") || exit 1
fi
count=$# bytes=0
if [ "$count" -eq 0 ]; then printf '0 0\n'; exit 0; fi
while IFS= read -r row; do
  dir=0
  if [ -d "$1" ]; then dir=1; fi
  relative=${1#./}
  printf '%s %s\0%s\0' "$row" "$dir" "$relative" >&3 || exit 1
  bytes=$((bytes + ${#row} + ${#relative} + 4))
  shift
done <<METADATA
$rows
METADATA
printf '%s %s\n' "$count" "$bytes"
]]

local scan_script = stat_setup .. [[
cd "$1" || exit 1
batch=$2
exec 3>&1
printf 'files\0'
errors=$(mktemp 2>/dev/null || echo "/tmp/rex-files-scan.$$")
totals=$(
  if [ "$3" = list ]; then
    find . ! -name . -prune -exec sh -c "$batch" sh "$flag" "$fields" {} +
  else
    if [ "$5" = hidden ]; then prune=.git; else prune='.*'; fi
    find . ! -name . -name "$prune" -prune -o ! -name . -ipath "$4" \
      -exec sh -c "$batch" sh "$flag" "$fields" {} +
  fi 2>"$errors"
)
status=$?
# Entries that vanished mid-scan are not a failed listing; anything else is.
if [ "$status" -ne 0 ] && grep -qv 'No such file or directory' "$errors"; then
  cat "$errors" >&2; rm -f "$errors"; exit 1
fi
rm -f "$errors"
set -- $totals
count=0 bytes=0
while [ "$#" -gt 0 ]; do
  count=$((count + $1)) bytes=$((bytes + $2))
  shift 2
done
printf 'end %s %s\0' "$count" "$bytes"
]]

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
  local pattern = ""
  if action == "search" then
    if type(query) ~= "string" or query:find("%z") then return nil, "Invalid file search" end
    -- Match a literal substring of the relative path, including glob punctuation.
    local literal = query:gsub("([%[%]%*%?\\])", "\\%1")
    pattern = "./*" .. literal .. "*"
  end
  return { "sh", "-c", scan_script, "sh", loc.path, batch,
    action, pattern, hidden and "hidden" or "visible" }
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

local function scan(loc, action, query, hidden)
  local argv, err = scan_argv(loc, action, query, hidden)
  if not argv then return nil, err end
  -- A remote host that stops answering reads as a timeout, not a hang.
  local limit = loc.host and action == "list" and 20 or 30
  local started = os.time()
  local data, err = fs.run(loc, argv, { timeout = limit })
  if not data and os.time() - started >= limit - 1 then
    err = ("Listing timed out after %d s · F3 to retry"):format(limit)
  end
  return decode_scan(loc, data, err)
end

function fs.list(loc)
  local entries, err = scan(loc, "list")
  if not entries then return nil, err end
  return entries, nil, loc
end

function fs.search(loc, query, show_hidden)
  return scan(loc, "search", query, show_hidden)
end

-- List in the background so a large or slow directory never holds back the
-- first frame. done(entries, err, loc) runs when the listing arrives.
function fs.list_async(page, loc, done)
  local argv, err = scan_argv(loc, "list")
  if not argv then return done(nil, err) end
  local limit = loc.host and 20 or 30
  local started = os.time()
  local command = assert(fs.command(loc, argv))
  return page:read_async(command, { timeout = limit }, function(result, failure)
    local data, problem = command_output(command[1], result, failure)
    if not data and os.time() - started >= limit - 1 then
      problem = ("Listing timed out after %d s · F3 to retry"):format(limit)
    end
    local entries, scan_err = decode_scan(loc, data, problem)
    if not entries then return done(nil, scan_err) end
    return done(entries, nil, loc)
  end, true)
end

function fs.search_async(page, loc, query, show_hidden, done)
  local argv, err = scan_argv(loc, "search", query, show_hidden)
  if not argv then return done(nil, err) end
  local command = assert(fs.command(loc, argv))
  return page:read_async(command, { timeout = 30 }, function(result, failure)
    return done(decode_scan(loc, command_output(command[1], result, failure)))
  end, true)
end

local info_script = stat_setup .. [[
row=$(stat "$flag" "$fields" "$1") || exit 1
dir=0
if [ -d "$1" ]; then dir=1; fi
printf '%s %s\0' "$row" "$dir"
if [ -L "$1" ]; then readlink -n "$1" || exit 1; fi
]]

function fs.info(loc)
  if not valid_location(loc) then return nil, "Invalid file location" end
  local data, err = fs.run(loc, { "sh", "-c", info_script, "sh", loc.path }, { timeout = loc.host and 8 or 30 })
  if not data then return nil, err end
  local split = data:find("\0", 1, true)
  local entry, uid, gid = metadata(split and data:sub(1, split - 1) or "")
  if not entry then return nil, "Invalid file properties" end
  local lines = { "Path     " .. fs.format(loc), "Type     " .. entry.kind }
  if entry.kind == "link" then
    lines[#lines + 1] = "Target   " .. printable(data:sub(split + 1))
  end
  lines[#lines + 1] = "Mode     " .. entry.mode
  lines[#lines + 1] = "Size     " .. entry.size .. " bytes"
  lines[#lines + 1] = "Owner    " .. uid .. " (UID)"
  lines[#lines + 1] = "Group    " .. gid .. " (GID)"
  lines[#lines + 1] = "Modified " .. os.date("%Y-%m-%d %H:%M:%S %z", entry.mtime)
  return table.concat(lines, "\n")
end

return fs
