-- One private listing per configured SSH endpoint. Only the list command
-- goes through this cache, never screen captures or keystrokes.
local bridge, directory = ...
directory = directory or (os.getenv("XDG_CACHE_HOME") or os.getenv("HOME") .. "/.cache") .. "/rex/tmux"
local cache = {}

local function path(addr)
  -- The inventory accepts SSH authorities only, with no path components.
  return directory .. "/" .. addr .. ".list"
end

local function read(addr)
  local file = io.open(path(addr), "r")
  if not file then return end
  local key = file:read("*l")
  local text = file:read("*a")
  file:close()
  -- Distinguish SSH users on case-insensitive filesystems. An empty listing
  -- is a successful read of a host with no sessions.
  if key == addr and (text == "" or #bridge.parse(text) > 0) then return text end
end

-- A detached job owns the write so closing the picker cannot stop it.
-- A newer request supersedes an older one, including an explicit refresh.
local update = [[
umask 077
dir=$1 file=$2 addr=$3
shift 3
mkdir -p "$dir" && printf '%s\n' "$$" > "$file.latest" || exec "$@"
out=$("$@") || exit $?
if [ "$(cat "$file.latest")" = "$$" ]; then
  tmp=$(mktemp "$dir/.listing.XXXXXXXX") && {
    {
      printf '%s\n' "$addr"
      if [ -n "$out" ]; then printf '%s\n' "$out"; fi
    } > "$tmp" && mv -f "$tmp" "$file"
  }
fi
printf '%s' "$out"
]]

function cache.start(addr, background)
  local argv = { "sh", "-c", update, "tmux-list", directory, path(addr), addr }
  for _, arg in ipairs(bridge.list(addr)) do argv[#argv + 1] = arg end
  return rex.exec.start(argv, { timeout = 6, stdin = "", detach = background })
end

function cache.list(hosts, refresh)
  local cached, jobs = {}, {}
  if not refresh then
    for _, host in ipairs(hosts) do cached[host.id] = read(host.id) end
  end
  for _, host in ipairs(hosts) do jobs[host.id] = cache.start(host.id, not refresh) end
  if next(cached) then return cached end

  -- A cold picker shares one short wait across all hosts. Slow requests
  -- keep running for the next opening. Bound manual refresh across all hosts too.
  local deadline = os.clock() + (refresh and 2 or 1)
  for _, host in ipairs(hosts) do
    local job = jobs[host.id]
    if job then
      local wait = math.max(0, deadline - os.clock())
      cached[host.id] = bridge.output(job:wait(wait))
    end
  end
  return cached
end

return cache
