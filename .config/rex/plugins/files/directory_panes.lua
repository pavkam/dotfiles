-- Directory panes advertise their current location under their native Rex block
-- ID. Resolve membership and labels against Rex before offering a destination.
local M = {}
local base_label = "📁 Files"

local launch = [[
set -eu
umask 077
root=${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/rex-files-panes-$(id -u)
mkdir -m 700 "$root" 2>/dev/null || { [ -d "$root" ] && [ ! -L "$root" ] && [ -O "$root" ]; }
chmod 700 "$root"
clean() {
  rm -f "$1/state" "$1/owner" "$1/.writing" "$1/.pending" "$1"/event-*
  rmdir "$1" 2>/dev/null || :
}
# A server killed without delivering HUP may leave a dead viewer's records.
for file in "$root"/*/owner; do
  [ -f "$file" ] || continue
  read -r owner < "$file" || continue
  case "$owner" in ''|*[!0-9]*) continue;; esac
  if ! kill -0 "$owner" 2>/dev/null; then clean "${file%/owner}"; fi
done
case "$REX_BLOCK" in block:*) ;; *) echo 'Files needs a Rex block' >&2; exit 1;; esac
id=${REX_BLOCK#block:}
case "$id" in ''|*[!0-9a-fA-F-]*) exit 1;; esac
[ "${#id}" -eq 36 ]
dir="$root/$id"
mkdir "$dir"
trap 'clean "$dir"' EXIT
trap 'exit 1' HUP INT TERM
printf '%s\n' "$$" > "$dir/owner"
export REX_FILES_PANES="$root"
"$@"
]]

function M.command(argv)
  local command = { "sh", "-c", launch, "rex-files" }
  for _, word in ipairs(argv) do command[#command + 1] = word end
  return command
end

local function read(path)
  local file = io.open(path, "rb")
  if not file then return nil end
  local text = file:read("*a")
  file:close()
  return text
end

local function write(tmp, path, text)
  local file, err = io.open(tmp, "wb")
  if not file then return nil, err end
  local ok, failure = file:write(text)
  local closed, close_err = file:close()
  if not ok or not closed then os.remove(tmp); return nil, failure or close_err end
  local moved, move_err = os.rename(tmp, path)
  if not moved then os.remove(tmp) end
  return moved, move_err
end

local function uuid(id)
  if type(id) ~= "string" then return nil end
  local value = id:match("^block:([%x%-]+)$")
  if value and #value == 36 then return value end
end

function M.new(host, fs, ui, open)
  local root = os.getenv("REX_FILES_PANES")
  local me = uuid(host.block_id)
  local panes = { id = host.block_id, label = base_label, open = open }
  if not root or not me then
    -- A viewer run directly from a shell can still open managed native panes.
    panes.list = function() return {} end
    panes.publish = function() return true end
    panes.poll = function() end
    panes.get = function() return nil, "This directory is outside a managed Files pane" end
    panes.focus, panes.notify = panes.get, panes.get
    return panes
  end
  local own = root .. "/" .. me
  local tmp = own .. "/.writing"
  local seq, pending, last_label = 0, {}, base_label
  local unavailable = "This Files pane is no longer available"

  local function exec(argv)
    local result, err = host.exec(argv)
    if result and result.ok then return result.stdout end
    return nil, err or (result and result.stderr) or "Could not read Rex panes"
  end

  -- Resolve the complete set in one native request. A block keeps its ID when
  -- renamed or moved to another tab/session, so never persist its placement.
  local function resolve(ids)
    if #ids == 0 then return {} end
    local response, err = host.call("target.resolve", { kinds = { "block" }, queries = ids })
    if not response then return nil, err end
    -- Session names tell otherwise identical panes apart in the pickers.
    local session_names = {}
    local listing = host.call("session.list", {})
    for _, session in ipairs(listing and listing.sessions or {}) do
      session_names[session.session_id] = session.label
    end
    local items = {}
    for _, row in ipairs(response.results or {}) do
      local block = row.target
      if row.status == "resolved" and block and block.window_id and block.block_id == row.query then
        local raw = read(root .. "/" .. uuid(block.block_id) .. "/state")
        local saved = raw and host.json.decode(raw)
        local loc = saved and fs.parse(saved.address)
        if loc then
          items[#items + 1] = { id = block.block_id, label = block.label, loc = loc, session_id = block.session_id,
            window_id = block.window_id, marks = saved.marks or 0, work_block = saved.work_block, session_name = session_names[block.session_id] }
        end
      end
    end
    return items
  end

  function panes.get(id)
    if not uuid(id) then return nil, unavailable end
    local items, err = resolve({id})
    if items and items[1] then return items[1] end
    return nil, err or unavailable
  end

  function panes.list()
    local names, err = exec{ "ls", "-1", root }
    if not names then return nil, err end
    local ids = {}
    for key in names:gmatch("[^\n]+") do
      local id = "block:" .. key
      if key ~= me and uuid(id) then ids[#ids + 1] = id end
    end
    return resolve(ids)
  end

  local function state(loc, marks)
    local address, err = fs.format(loc)
    if not address then return nil, err end
    local state = assert(host.json.encode{ address = address, marks = marks, work_block = host.args.work_block })
    return write(tmp, own .. "/state", state)
  end
  panes.set_marks = state
  function panes.publish(loc)
    local ok, failure = state(loc, 0)
    if not ok then return nil, failure end
    local block = panes.get(host.block_id)
    if block then
      if block.label == last_label or block.label == base_label then
        local name = ui.display(loc.path:match("[^/]+$") or "/")
        local label = base_label .. " · " .. ui.fit_head(name, 32) .. " · " .. me:sub(-8)
        if label ~= block.label then host.session.set_block_label{ block_id = host.block_id, label = label } end
        last_label, panes.label = label, label
      else
        panes.label = block.label -- retain a custom native label
      end
    end
    return true
  end

  function panes.focus(id)
    local item, err = panes.get(id)
    if not item then return nil, err end
    if item.session_id == host.session_id then
      local ok, failure = host.session.focus_block{ block_id = id }
      return ok and true or nil, failure
    end
    local result, failure = exec{ "rex", "focus", "-s", item.session_id, id }
    return result and true or nil, failure
  end

  function panes.notify(id, kind, from, to, marks)
    local item, err = panes.get(id)
    if not item then return nil, err end
    local source, dest = fs.format(from), fs.format(to)
    if not source or not dest or (kind ~= "compare" and kind ~= "refresh") then
      return nil, "Invalid directory update"
    end
    local dir = root .. "/" .. uuid(id)
    seq = seq + 1
    local name = ("event-%012d-%s-%012d"):format(os.time(), me, seq)
    local event = assert(host.json.encode{ kind = kind, marks = marks, from = source, to = dest, source_id = host.block_id })
    local ok, failure = write(tmp, dir .. "/" .. name, event)
    if not ok then return nil, failure end
    local flag, flag_err = io.open(dir .. "/.pending", "a")
    if not flag then return nil, flag_err end
    return flag:close()
  end

  function panes.poll()
    if #pending == 0 then
      if not os.remove(own .. "/.pending") then return nil end
      local names = exec{ "ls", "-1", own }
      if not names then return nil end
      for name in names:gmatch("[^\n]+") do
        if name:match("^event%-%d+%-%x[%x%-]+$") then pending[#pending + 1] = name end
      end
    end
    local name = table.remove(pending, 1)
    if not name then return nil end
    local path = own .. "/" .. name
    local data = read(path)
    os.remove(path)
    local e = data and host.json.decode(data)
    if e and uuid(e.source_id) and (e.kind == "compare" or e.kind == "refresh") then
      local from, to = fs.parse(e.from), fs.parse(e.to)
      if from and to then return { source_id = e.source_id, kind = e.kind, marks = e.marks, from = from, to = to } end
    end
  end
  return panes
end

return M
